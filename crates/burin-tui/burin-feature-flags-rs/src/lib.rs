//! Rust read-client for the Burin Workbench feature-flag cache.
//!
//! This crate is intentionally a thin cache reader so the Rust surface
//! cannot disagree with the TS, Swift, or future Harn SDKs about which
//! variant a flag resolved to. Same files, same merge order:
//!
//! 1. `BURIN_FLAGS_LOCAL_FILE` (default `~/.burin/flags.local.json`) — hand-edited
//!    dev overrides; wins when present.
//! 2. `BURIN_FLAGS_FILE` (default `~/.burin/flags.json`) — daemon-managed server
//!    evaluation cache.
//! 3. Caller-supplied fallback.
//!
//! Filesystem hosts and hosts supplying already-read bytes use the same
//! snapshot resolver. Neither performs targeting evaluation locally.

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{BTreeMap, BTreeSet, HashMap};
use std::env;
#[cfg(test)]
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::OnceLock;
use std::time::SystemTime;
#[cfg(test)]
use time::format_description::well_known::Rfc3339;
#[cfg(test)]
use time::OffsetDateTime;

mod read_status;
use read_status::{parse_cache, resolve_overlay};
pub use read_status::{FlagCacheDisposition, FlagOverlayDisposition};

#[rustfmt::skip]
mod launch_surface_generated;
pub use launch_surface_generated::LaunchSurface;

const CACHE_POLICY_JSON: &str =
    include_str!("../../../../Sources/BurinCore/Resources/feature-flag-cache-policy.fixture.json");

#[derive(Debug, Clone, Copy, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub struct FeatureFlagCachePolicy {
    pub refresh_interval_seconds: u64,
    pub maximum_cache_age_seconds: u64,
    pub maximum_future_skew_seconds: u64,
}

/// Authoritative cache policy embedded from the cross-surface fixture.
#[must_use]
pub fn cache_policy() -> &'static FeatureFlagCachePolicy {
    static POLICY: OnceLock<FeatureFlagCachePolicy> = OnceLock::new();
    POLICY.get_or_init(|| {
        serde_json::from_str(CACHE_POLICY_JSON)
            .expect("feature-flag-cache-policy.fixture.json must be valid")
    })
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum FlagSource {
    Rollout,
    Override,
    Default,
    Disabled,
    Local,
}

#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
pub struct FlagValue {
    pub variant: String,
    pub source: FlagSource,
}

pub const ENABLED_VARIANTS: &[&str] = &["on", "true", "enabled"];

impl FlagValue {
    /// True when the variant is one of the conventional "on" sentinels —
    /// matches the TS and Swift SDKs exactly so a `feature_flags.is_on`
    /// check returns the same bool everywhere.
    pub fn is_on(&self) -> bool {
        ENABLED_VARIANTS.contains(&self.variant.as_str())
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct FlagCacheContext {
    #[serde(rename = "userId", default)]
    pub user_id: Option<String>,
    #[serde(default)]
    pub project: Option<String>,
    #[serde(default)]
    pub env: Option<String>,
    #[serde(default)]
    pub role: Option<String>,
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
pub struct FlagCachePayload {
    #[serde(rename = "evaluated_at")]
    pub evaluated_at: String,
    #[serde(default)]
    pub context: FlagCacheContext,
    pub flags: HashMap<String, FlagValue>,
}

/// Local overlay format — either a string variant or a boolean. Bools
/// are mapped to "on"/"off" so the overlay is human-friendly to edit
/// by hand.
#[derive(Debug, Clone, Deserialize)]
#[serde(untagged)]
enum OverlayEntry {
    Boolean(bool),
    Variant(String),
}

impl OverlayEntry {
    fn resolved_variant(&self) -> String {
        match self {
            OverlayEntry::Boolean(true) => "on".to_string(),
            OverlayEntry::Boolean(false) => "off".to_string(),
            OverlayEntry::Variant(s) => s.clone(),
        }
    }
}

pub fn default_burin_home() -> PathBuf {
    if let Some(path) = env_path("BURIN_HOME") {
        return path;
    }
    let mut home = dirs_home_dir();
    home.push(".burin");
    home
}

fn dirs_home_dir() -> PathBuf {
    if let Some(path) = env_path("HOME") {
        return path;
    }
    if let Some(path) = env_path("USERPROFILE") {
        return path;
    }
    PathBuf::from(".")
}

pub fn cache_path() -> PathBuf {
    if let Some(path) = env_path("BURIN_FLAGS_FILE") {
        return path;
    }
    default_burin_home().join("flags.json")
}

pub fn local_overlay_path() -> PathBuf {
    if let Some(path) = env_path("BURIN_FLAGS_LOCAL_FILE") {
        return path;
    }
    default_burin_home().join("flags.local.json")
}

fn env_path(name: &str) -> Option<PathBuf> {
    let value = env::var(name).ok()?;
    let trimmed = value.trim();
    if trimmed.is_empty() {
        None
    } else {
        Some(PathBuf::from(trimmed))
    }
}

// ---------------------------------------------------------------------------
// Local-overlay authoring
//
// Resolution stays a pure read (above); these helpers only read/write the
// hand-editable dev overlay (`flags.local.json`) so a surface — e.g. the TUI
// `/flags set` command — can drop a local override without the user opening an
// editor. The overlay shape is owned here (key -> bool | string variant), so
// keeping the authoring logic in this crate is what stops it diverging.
// ---------------------------------------------------------------------------

/// Read the local overlay as a raw JSON object (`key -> bool | string`). Returns
/// an empty map when the file is absent or blank. Errors — rather than silently
/// returning empty — when the file exists but isn't a JSON object, so a writer
/// never clobbers content it failed to parse.
pub fn read_local_overlay_map(path: &Path) -> Result<Map<String, Value>, String> {
    let raw = match burin_tui_durable_file::read_to_string(path) {
        Ok(value) => value,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => return Ok(Map::new()),
        Err(err) => return Err(format!("read {}: {err}", path.display())),
    };
    if raw.trim().is_empty() {
        return Ok(Map::new());
    }
    match serde_json::from_str::<Value>(&raw) {
        Ok(Value::Object(map)) => Ok(map),
        Ok(_) => Err(format!("{} is not a JSON object", path.display())),
        Err(err) => Err(format!("parse {}: {err}", path.display())),
    }
}

/// Write the local overlay object back to `path`, creating the parent directory
/// if needed. Pretty-printed with a trailing newline so it stays comfortable to
/// hand-edit.
pub fn write_local_overlay_map(path: &Path, map: &Map<String, Value>) -> Result<(), String> {
    burin_tui_durable_file::replace_json(path, map).map_err(|error| error.to_string())
}

pub fn read_cache() -> Option<FlagCachePayload> {
    read_cache_at(&cache_path(), SystemTime::now())
}

fn read_cache_at(path: &PathBuf, now: SystemTime) -> Option<FlagCachePayload> {
    let raw = burin_tui_durable_file::read_to_string(path).ok()?;
    parse_cache(&raw, now).ok()
}

/// Validate payload and timestamp syntax before replacing the cache.
/// Freshness depends on the observation time supplied to a snapshot.
pub fn parse_cache_response(raw: &str) -> Result<FlagCachePayload, FlagCacheDisposition> {
    read_status::parse_response(raw).map(|(payload, _)| payload)
}

/// Resolved flag facts frozen at the supplied observation time.
///
/// Missing, malformed, stale or excessively future-dated server bytes supply
/// no cache values. Local overrides remain independent of cache freshness;
/// an invalid overlay rejects the whole overlay, as the filesystem reader did.
/// Unknown keys remain absent from `resolved()` and use the caller's fallback
/// through `variant()`. No environment, filesystem or clock is read here.
#[derive(Debug, Clone, Default)]
pub struct FeatureFlagSnapshot {
    cache: Option<FlagCachePayload>,
    overlay: HashMap<String, OverlayEntry>,
    cache_disposition: FlagCacheDisposition,
    overlay_disposition: FlagOverlayDisposition,
}

/// Explicit local requests; malformed input must not count as a measured empty request.
#[derive(Debug, Serialize)]
pub struct FeatureFlagRequests {
    pub variants: BTreeMap<String, String>,
    pub valid: bool,
}

impl FeatureFlagSnapshot {
    pub fn from_contents(cache: Option<&str>, overlay: Option<&str>, now: SystemTime) -> Self {
        let (cache, cache_disposition) = match cache.map(|raw| parse_cache(raw, now)) {
            None => (None, FlagCacheDisposition::Missing),
            Some(Ok(payload)) => (Some(payload), FlagCacheDisposition::Ready),
            Some(Err(reason)) => (None, reason),
        };
        let (overlay, overlay_disposition) = resolve_overlay(overlay);
        Self {
            cache,
            overlay,
            cache_disposition,
            overlay_disposition,
        }
    }

    pub fn cache_disposition(&self) -> FlagCacheDisposition {
        self.cache_disposition
    }

    pub fn overlay_disposition(&self) -> FlagOverlayDisposition {
        self.overlay_disposition
    }

    pub fn requested(&self) -> FeatureFlagRequests {
        FeatureFlagRequests {
            variants: self
                .overlay
                .iter()
                .map(|(key, value)| (key.clone(), value.resolved_variant()))
                .collect(),
            valid: self.overlay_disposition != FlagOverlayDisposition::Malformed,
        }
    }

    pub fn variant(&self, key: &str, fallback: &str) -> FlagValue {
        if let Some(local) = self.overlay.get(key) {
            return FlagValue {
                variant: local.resolved_variant(),
                source: FlagSource::Local,
            };
        }
        if let Some(payload) = &self.cache {
            if let Some(remote) = payload.flags.get(key) {
                return remote.clone();
            }
        }
        FlagValue {
            variant: fallback.to_string(),
            source: FlagSource::Default,
        }
    }

    pub fn is_enabled(&self, key: &str) -> bool {
        self.variant(key, "off").is_on()
    }

    /// Union of cache and overlay keys in deterministic order, using the same
    /// precedence and provenance as a single-key read.
    pub fn resolved(&self) -> BTreeMap<String, FlagValue> {
        let mut keys: BTreeSet<&str> = BTreeSet::new();
        if let Some(payload) = &self.cache {
            keys.extend(payload.flags.keys().map(String::as_str));
        }
        keys.extend(self.overlay.keys().map(String::as_str));
        keys.into_iter()
            .map(|key| (key.to_string(), self.variant(key, "off")))
            .collect()
    }
}

/// Cache reader. Snapshot semantics — pull `refresh()` to re-read disk.
pub struct FeatureFlags {
    cache_path: PathBuf,
    overlay_path: PathBuf,
    snapshot: FeatureFlagSnapshot,
    overlay_read_valid: bool,
    clock: Box<dyn Fn() -> SystemTime + Send + Sync>,
}

impl FeatureFlags {
    /// Construct using the canonical `BURIN_FLAGS_FILE` /
    /// `BURIN_FLAGS_LOCAL_FILE` / `BURIN_HOME` defaults.
    pub fn new() -> Self {
        Self::with_paths(cache_path(), local_overlay_path())
    }

    /// Construct against explicit paths. Tests inject tmpdir paths via
    /// this constructor so parallel runs don't stomp on a shared
    /// `BURIN_HOME` env var.
    pub fn with_paths(cache_path: PathBuf, overlay_path: PathBuf) -> Self {
        Self::with_paths_and_clock(cache_path, overlay_path, SystemTime::now)
    }

    /// Construct against explicit paths and a deterministic clock. This is the
    /// owning test seam for cache expiry; production callers use
    /// [`Self::with_paths`] and therefore re-evaluate freshness against wall
    /// time on every [`Self::refresh`].
    pub fn with_paths_and_clock(
        cache_path: PathBuf,
        overlay_path: PathBuf,
        clock: impl Fn() -> SystemTime + Send + Sync + 'static,
    ) -> Self {
        let mut f = Self {
            cache_path,
            overlay_path,
            snapshot: FeatureFlagSnapshot::default(),
            overlay_read_valid: false,
            clock: Box::new(clock),
        };
        f.refresh();
        f
    }

    /// Re-read both files from disk. Returns true if either changed.
    pub fn refresh(&mut self) -> bool {
        let now = (self.clock)();
        let cache = burin_tui_durable_file::read_to_string(&self.cache_path).ok();
        let overlay_read = burin_tui_durable_file::read_to_string(&self.overlay_path);
        self.overlay_read_valid = overlay_read.is_ok()
            || overlay_read
                .as_ref()
                .is_err_and(|error| error.kind() == std::io::ErrorKind::NotFound);
        let overlay = overlay_read.ok();
        let next = FeatureFlagSnapshot::from_contents(cache.as_deref(), overlay.as_deref(), now);
        let changed = cache_differs(&self.snapshot.cache, &next.cache)
            || overlay_differs(&self.snapshot.overlay, &next.overlay);
        self.snapshot = next;
        changed
    }

    pub fn variant(&self, key: &str, fallback: &str) -> FlagValue {
        self.snapshot.variant(key, fallback)
    }

    pub fn is_enabled(&self, key: &str) -> bool {
        self.snapshot.is_enabled(key)
    }

    /// Every flag with a known effective value: the union of the server-cache
    /// keys and the local-overlay keys, each resolved through the same merge
    /// order as [`Self::variant`], keyed for deterministic (sorted) iteration.
    /// Mirrors the Swift SDK's effective-values snapshot so an enumerating
    /// caller — a `/flags` readout, a diagnostics dump — sees the same set as
    /// every other surface. Flags not present in either file are absent here
    /// (a caller asking for one still gets the fallback via [`Self::variant`]).
    pub fn resolved(&self) -> BTreeMap<String, FlagValue> {
        self.snapshot.resolved()
    }

    pub fn requested(&self) -> FeatureFlagRequests {
        let mut requested = self.snapshot.requested();
        requested.valid &= self.overlay_read_valid;
        requested
    }
}

impl Default for FeatureFlags {
    fn default() -> Self {
        Self::new()
    }
}

fn cache_differs(a: &Option<FlagCachePayload>, b: &Option<FlagCachePayload>) -> bool {
    match (a, b) {
        (None, None) => false,
        (Some(_), None) | (None, Some(_)) => true,
        (Some(x), Some(y)) => {
            x.evaluated_at != y.evaluated_at
                || x.flags.len() != y.flags.len()
                || x.flags.iter().any(|(k, v)| y.flags.get(k) != Some(v))
        }
    }
}

fn overlay_differs(a: &HashMap<String, OverlayEntry>, b: &HashMap<String, OverlayEntry>) -> bool {
    if a.len() != b.len() {
        return true;
    }
    for (k, v) in a {
        match b.get(k) {
            None => return true,
            Some(other) => {
                if v.resolved_variant() != other.resolved_variant() {
                    return true;
                }
            }
        }
    }
    false
}

#[cfg(test)]
mod snapshot_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::sync::Mutex;
    use tempfile::TempDir;

    static ENV_LOCK: Mutex<()> = Mutex::new(());

    struct TestEnv {
        _dir: TempDir,
        burin_home: PathBuf,
    }

    impl TestEnv {
        fn new() -> Self {
            let dir = TempDir::new().unwrap();
            let burin_home = dir.path().join(".burin");
            fs::create_dir_all(&burin_home).unwrap();
            Self {
                _dir: dir,
                burin_home,
            }
        }

        fn cache_path(&self) -> PathBuf {
            self.burin_home.join("flags.json")
        }

        fn overlay_path(&self) -> PathBuf {
            self.burin_home.join("flags.local.json")
        }

        fn write_cache(&self, body: &str) {
            fs::write(self.cache_path(), body).unwrap();
        }

        fn write_overlay(&self, body: &str) {
            fs::write(self.overlay_path(), body).unwrap();
        }

        fn make_flags(&self) -> FeatureFlags {
            FeatureFlags::with_paths_and_clock(self.cache_path(), self.overlay_path(), fixture_now)
        }
    }

    fn fixture_now() -> SystemTime {
        SystemTime::from(
            OffsetDateTime::parse("2026-05-27T00:05:00Z", &Rfc3339)
                .expect("valid fixture timestamp"),
        )
    }

    #[test]
    fn fallback_when_cache_missing() {
        let env = TestEnv::new();
        let flags = env.make_flags();
        let v = flags.variant("portal.session_breakdown", "off");
        assert_eq!(v.variant, "off");
        assert_eq!(v.source, FlagSource::Default);
    }

    #[test]
    fn server_cache_values_are_resolved() {
        let env = TestEnv::new();
        env.write_cache(
            r#"{
              "evaluated_at": "2026-05-27T00:00:00Z",
              "context": { "userId": "u-1", "project": "/p", "env": "production", "role": "member" },
              "flags": {
                "portal.session_breakdown": { "variant": "on", "source": "rollout" },
                "ui.dark_default": { "variant": "off", "source": "default" }
              }
            }"#,
        );
        let flags = env.make_flags();
        assert!(flags.is_enabled("portal.session_breakdown"));
        assert_eq!(
            flags.variant("portal.session_breakdown", "off").source,
            FlagSource::Rollout
        );
        assert!(!flags.is_enabled("ui.dark_default"));
    }

    #[test]
    fn local_overlay_beats_server_cache() {
        let env = TestEnv::new();
        env.write_cache(
            r#"{
              "evaluated_at": "2026-05-27T00:00:00Z",
              "context": { "userId": "u-1", "project": null, "env": "production", "role": "member" },
              "flags": { "x.y": { "variant": "on", "source": "rollout" } }
            }"#,
        );
        env.write_overlay(r#"{ "x.y": "off", "p.q": true }"#);
        let flags = env.make_flags();
        let xy = flags.variant("x.y", "off");
        assert_eq!(xy.variant, "off");
        assert_eq!(xy.source, FlagSource::Local);
        let pq = flags.variant("p.q", "off");
        assert_eq!(pq.variant, "on");
        assert_eq!(pq.source, FlagSource::Local);
    }

    #[test]
    fn resolved_unions_cache_and_overlay_in_sorted_order() {
        let env = TestEnv::new();
        env.write_cache(
            r#"{
              "evaluated_at": "2026-05-27T00:00:00Z",
              "context": {},
              "flags": {
                "b.flag": { "variant": "on", "source": "rollout" },
                "a.flag": { "variant": "off", "source": "default" }
              }
            }"#,
        );
        env.write_overlay(r#"{ "c.flag": true, "a.flag": "experimental" }"#);
        let flags = env.make_flags();
        let resolved = flags.resolved();

        // Union of cache + overlay keys, sorted (BTreeMap iteration order).
        let keys: Vec<&str> = resolved.keys().map(String::as_str).collect();
        assert_eq!(keys, vec!["a.flag", "b.flag", "c.flag"]);

        // Overlay wins over the cache for a shared key.
        assert_eq!(resolved["a.flag"].variant, "experimental");
        assert_eq!(resolved["a.flag"].source, FlagSource::Local);
        // Cache-only key keeps its server source.
        assert_eq!(resolved["b.flag"].variant, "on");
        assert_eq!(resolved["b.flag"].source, FlagSource::Rollout);
        // Overlay-only boolean shorthand resolves to "on"/local.
        assert_eq!(resolved["c.flag"].variant, "on");
        assert_eq!(resolved["c.flag"].source, FlagSource::Local);
    }

    #[test]
    fn resolved_is_empty_without_cache_or_overlay() {
        let env = TestEnv::new();
        assert!(env.make_flags().resolved().is_empty());
    }

    #[test]
    fn overlay_map_round_trips_and_resolves() {
        let env = TestEnv::new();
        let path = env.overlay_path();

        // Absent file reads as an empty map.
        assert!(read_local_overlay_map(&path).unwrap().is_empty());

        // Author two overrides (string + boolean shorthand), write, read back.
        let mut map = read_local_overlay_map(&path).unwrap();
        map.insert("a.b".into(), Value::String("on".into()));
        map.insert("c.d".into(), Value::Bool(true));
        write_local_overlay_map(&path, &map).unwrap();

        let back = read_local_overlay_map(&path).unwrap();
        assert_eq!(back.get("a.b"), Some(&Value::String("on".into())));
        assert_eq!(back.get("c.d"), Some(&Value::Bool(true)));

        // The written overlay resolves through the reader as a local override.
        let flags = env.make_flags();
        assert_eq!(flags.variant("a.b", "off").variant, "on");
        assert_eq!(flags.variant("a.b", "off").source, FlagSource::Local);
        assert_eq!(flags.variant("c.d", "off").variant, "on");

        // Unset one key, then clear everything.
        let mut map = read_local_overlay_map(&path).unwrap();
        map.remove("a.b");
        write_local_overlay_map(&path, &map).unwrap();
        assert!(read_local_overlay_map(&path).unwrap().get("a.b").is_none());

        write_local_overlay_map(&path, &Map::new()).unwrap();
        assert!(read_local_overlay_map(&path).unwrap().is_empty());
    }

    #[test]
    fn read_local_overlay_rejects_a_non_object() {
        let env = TestEnv::new();
        let path = env.overlay_path();
        fs::write(&path, "[1, 2, 3]").unwrap();
        assert!(read_local_overlay_map(&path).is_err());
    }

    #[test]
    fn boolean_overlay_shorthand() {
        let env = TestEnv::new();
        env.write_overlay(r#"{ "a.b": true, "c.d": false, "e.f": "experimental" }"#);
        let flags = env.make_flags();
        assert_eq!(flags.variant("a.b", "off").variant, "on");
        assert_eq!(flags.variant("c.d", "off").variant, "off");
        assert_eq!(flags.variant("e.f", "off").variant, "experimental");
    }

    #[test]
    fn malformed_cache_returns_fallback() {
        let env = TestEnv::new();
        env.write_cache("{ not valid json");
        let flags = env.make_flags();
        assert_eq!(flags.variant("anything", "off").variant, "off");
        assert_eq!(flags.variant("anything", "off").source, FlagSource::Default);
    }

    #[test]
    fn stale_cache_falls_back_while_local_overlay_survives() {
        let env = TestEnv::new();
        env.write_cache(
            r#"{
              "evaluated_at": "2026-05-26T00:00:00Z",
              "context": {},
              "flags": {
                "server.only": { "variant": "on", "source": "rollout" },
                "locally.pinned": { "variant": "on", "source": "rollout" }
              }
            }"#,
        );
        env.write_overlay(r#"{ "locally.pinned": true }"#);

        let flags = env.make_flags();

        assert_eq!(
            flags.variant("server.only", "off").source,
            FlagSource::Default
        );
        assert_eq!(flags.variant("server.only", "off").variant, "off");
        assert_eq!(
            flags.variant("locally.pinned", "off").source,
            FlagSource::Local
        );
        assert_eq!(flags.variant("locally.pinned", "off").variant, "on");
    }

    #[test]
    fn cache_policy_is_three_refresh_intervals() {
        let policy = cache_policy();
        assert_eq!(policy.refresh_interval_seconds, 300);
        assert_eq!(policy.maximum_cache_age_seconds, 900);
        assert_eq!(policy.maximum_future_skew_seconds, 300);
    }

    #[test]
    fn refresh_detects_changes() {
        let env = TestEnv::new();
        env.write_cache(
            r#"{
              "evaluated_at": "2026-05-27T00:00:00Z",
              "context": {},
              "flags": { "x.y": { "variant": "off", "source": "default" } }
            }"#,
        );
        let mut flags =
            FeatureFlags::with_paths_and_clock(env.cache_path(), env.overlay_path(), fixture_now);
        assert!(!flags.is_enabled("x.y"));
        env.write_cache(
            r#"{
              "evaluated_at": "2026-05-27T00:00:01Z",
              "context": {},
              "flags": { "x.y": { "variant": "on", "source": "rollout" } }
            }"#,
        );
        let changed = flags.refresh();
        assert!(changed);
        assert!(flags.is_enabled("x.y"));
    }

    #[test]
    fn unreadable_overlay_is_not_an_empty_success() {
        let env = TestEnv::new();
        let mut flags = env.make_flags();
        assert!(flags.requested().valid);
        std::fs::write(env.overlay_path(), [0xff]).unwrap();
        flags.refresh();
        assert!(!flags.requested().valid);
        assert!(flags.requested().variants.is_empty());
        env.write_overlay(r#"{"requested":true}"#);
        flags.refresh();
        assert!(flags.requested().valid);
        assert_eq!(flags.requested().variants["requested"], "on");
    }

    #[test]
    fn is_on_recognizes_truthy_variants() {
        for v in &["on", "true", "enabled"] {
            let value = FlagValue {
                variant: v.to_string(),
                source: FlagSource::Rollout,
            };
            assert!(value.is_on(), "{v} should be on");
        }
        for v in &["off", "false", "experimental"] {
            let value = FlagValue {
                variant: v.to_string(),
                source: FlagSource::Default,
            };
            assert!(!value.is_on(), "{v} should not be on");
        }
    }

    #[test]
    fn env_paths_trim_whitespace_and_ignore_blank_values() {
        let _guard = ENV_LOCK.lock().unwrap();
        let _burin_home = EnvRestore::capture("BURIN_HOME");
        let _home = EnvRestore::capture("HOME");
        env::set_var("BURIN_HOME", "  /tmp/burin-flags  ");
        assert_eq!(default_burin_home(), PathBuf::from("/tmp/burin-flags"));

        env::set_var("BURIN_HOME", "  ");
        env::set_var("HOME", "/tmp/home");
        assert_eq!(default_burin_home(), PathBuf::from("/tmp/home/.burin"));
    }

    struct EnvRestore {
        name: &'static str,
        value: Option<String>,
    }

    impl EnvRestore {
        fn capture(name: &'static str) -> Self {
            Self {
                name,
                value: env::var(name).ok(),
            }
        }
    }

    impl Drop for EnvRestore {
        fn drop(&mut self) {
            match &self.value {
                Some(value) => env::set_var(self.name, value),
                None => env::remove_var(self.name),
            }
        }
    }
}
