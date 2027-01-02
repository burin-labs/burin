//! TUI accessor over the shared `burin-feature-flags` cache reader.
//!
//! The reader resolves the SAME files (`~/.burin/flags.json` plus the
//! `~/.burin/flags.local.json` dev overlay) with the SAME precedence as the
//! Swift (`Sources/BurinCore/Services/FeatureFlags.swift`) and Harn
//! (`lib/host/feature-flags.harn`) SDKs, so a flag's effective variant is
//! identical on every surface. Targeting is evaluated server-side; this is a
//! pure read client.
//!
//! Any TUI crate that wants to gate behavior on an admin/dev/percent-rollout
//! flag can do so in one line:
//!
//! ```ignore
//! if burin_tui_util::feature_flags::load().is_enabled("agent.computer_use") {
//!     // ... gated behavior ...
//! }
//! ```
//!
//! The `/flags` slash command (see `run_flags_command`) surfaces the resolved
//! set so a dogfooder can see what's active and where to edit a local override.

use serde_json::{Map, Value};
use std::path::Path;

pub use burin_feature_flags::{
    cache_path, local_overlay_path, FeatureFlags, FlagSource, FlagValue, LaunchSurface,
};

/// A fresh flag snapshot read from the canonical cache + overlay paths. Snapshot
/// semantics: construct again (or call [`FeatureFlags::refresh`]) to pick up a
/// disk change. Cheap — two small JSON reads that degrade to all-off on any I/O
/// or parse error.
#[must_use]
pub fn load() -> FeatureFlags {
    FeatureFlags::new()
}

/// Project resolved variants without discarding treatment-specific strings.
fn variants_object(flags: &FeatureFlags) -> Value {
    let mut map = Map::new();
    for (key, value) in flags.resolved() {
        map.insert(key, Value::String(value.variant));
    }
    Value::Object(map)
}

/// Insert the host-resolved variant map and request provenance into a
/// `pipeline_input` overlay. Inserted authoritatively (call this AFTER any
/// overlay merge) so the freshly host-resolved map is never shadowed by a
/// persisted or env-supplied overlay.
pub fn inject_feature_flag_variants(overlay: &mut Map<String, Value>) {
    let flags = load();
    overlay.insert("feature_flag_variants".to_string(), variants_object(&flags));
    overlay.insert(
        "feature_flag_requests".to_string(),
        serde_json::to_value(flags.requested()).expect("flag requests serialize"),
    );
}

/// Drive the `/flags` command:
/// - `/flags` — list every resolved flag and its source.
/// - `/flags <key>` — resolve a single flag (`off`/`default` fallback).
/// - `/flags set <key> <value>` — write a dev override into the local overlay.
/// - `/flags unset <key>` — drop one dev override.
/// - `/flags clear` — drop every dev override.
///
/// The mutating subcommands only touch the hand-editable local overlay; server
/// targeting is never changed from here.
pub fn run_flags_command(args: &[String]) -> Result<String, String> {
    let cleaned: Vec<&str> = args
        .iter()
        .map(|arg| arg.trim())
        .filter(|arg| !arg.is_empty())
        .collect();
    match cleaned.split_first() {
        None => Ok(render_overview(
            &load(),
            &cache_path(),
            &local_overlay_path(),
        )),
        Some((&"set", rest)) => set_override(rest),
        Some((&"unset", rest)) | Some((&"remove", rest)) => unset_override(rest),
        Some((&"clear", _)) => clear_overrides(),
        Some((&key, _)) => Ok(render_one(&load(), key)),
    }
}

const COMPUTER_USE_FLAG: &str = "agent.computer_use";

/// Plain-language control over the existing Harn-owned computer-use flag.
pub fn run_computer_command(args: &[String]) -> Result<String, String> {
    let action = args.first().map(|value| value.trim()).unwrap_or("status");
    match action {
        "status" => {
            let enabled = load().is_enabled(COMPUTER_USE_FLAG);
            Ok(format!(
                "Computer control is {}. Use /computer on or /computer off. Changes apply to new sessions.",
                if enabled { "on" } else { "off" }
            ))
        }
        "on" | "enable" => set_computer_use_at(&local_overlay_path(), true),
        "off" | "disable" => set_computer_use_at(&local_overlay_path(), false),
        _ => Err("Usage: /computer [status|on|off]".to_string()),
    }
}

fn set_computer_use_at(overlay: &Path, enabled: bool) -> Result<String, String> {
    set_override_at(
        overlay,
        &[COMPUTER_USE_FLAG, if enabled { "on" } else { "off" }],
    )?;
    Ok(format!(
        "Computer control is {} for new sessions. Restart Burin to apply this change.",
        if enabled { "on" } else { "off" }
    ))
}

// The mutating subcommands split into a thin path-resolving wrapper plus an
// `_at` core that takes the overlay path explicitly, so tests drive the core
// against a tempfile without touching process-global `BURIN_FLAGS_LOCAL_FILE`.

/// `/flags set <key> <value>` — store a local override. The value is kept
/// verbatim as a string variant so named variants (`experimental`) work
/// alongside `on`/`off`; the reader treats `on`/`true`/`enabled` as truthy.
fn set_override(rest: &[&str]) -> Result<String, String> {
    set_override_at(&local_overlay_path(), rest)
}

fn set_override_at(overlay: &Path, rest: &[&str]) -> Result<String, String> {
    let (key, value) = match rest {
        [key, value] => (*key, *value),
        _ => return Err("usage: /flags set <key> <value>".to_string()),
    };
    let mut map = burin_feature_flags::read_local_overlay_map(overlay)?;
    map.insert(key.to_string(), Value::String(value.to_string()));
    burin_feature_flags::write_local_overlay_map(overlay, &map)?;
    Ok(format!(
        "Set local override {key} = {value}\n  wrote {}",
        overlay.display()
    ))
}

/// `/flags unset <key>` — drop a single local override.
fn unset_override(rest: &[&str]) -> Result<String, String> {
    unset_override_at(&local_overlay_path(), rest)
}

fn unset_override_at(overlay: &Path, rest: &[&str]) -> Result<String, String> {
    let key = match rest {
        [key] => *key,
        _ => return Err("usage: /flags unset <key>".to_string()),
    };
    let mut map = burin_feature_flags::read_local_overlay_map(overlay)?;
    if map.remove(key).is_none() {
        return Ok(format!("No local override for {key} — nothing to unset"));
    }
    burin_feature_flags::write_local_overlay_map(overlay, &map)?;
    Ok(format!(
        "Removed local override {key}\n  wrote {}",
        overlay.display()
    ))
}

/// `/flags clear` — drop every local override.
fn clear_overrides() -> Result<String, String> {
    clear_overrides_at(&local_overlay_path())
}

fn clear_overrides_at(overlay: &Path) -> Result<String, String> {
    let map = burin_feature_flags::read_local_overlay_map(overlay)?;
    if map.is_empty() {
        return Ok("No local overrides to clear".to_string());
    }
    let count = map.len();
    burin_feature_flags::write_local_overlay_map(overlay, &Map::new())?;
    Ok(format!(
        "Cleared {count} local override(s)\n  wrote {}",
        overlay.display()
    ))
}

/// Human label for a resolved flag's [`FlagSource`].
fn source_label(source: &FlagSource) -> &'static str {
    match source {
        FlagSource::Rollout => "rollout",
        FlagSource::Override => "override",
        FlagSource::Default => "default",
        FlagSource::Disabled => "disabled",
        FlagSource::Local => "local override",
    }
}

/// Pure formatter for the no-argument overview. `cache`/`overlay` are reported
/// so a reader knows which files back the values and where to drop a local
/// override. Pure in its inputs (no disk reads) so it is unit-testable.
#[must_use]
pub fn render_overview(flags: &FeatureFlags, cache: &Path, overlay: &Path) -> String {
    let resolved = flags.resolved();
    let mut out = String::from("Feature flags\n");
    out.push_str(&format!("  cache:   {}\n", cache.display()));
    out.push_str(&format!("  overlay: {}\n", overlay.display()));
    if resolved.is_empty() {
        out.push_str(
            "\n  (no flags resolved — the server cache and local overlay are empty or absent)\n",
        );
        out.push_str(&format!(
            "  Drop a dev override in {} — e.g. {{ \"agent.computer_use\": true }}\n",
            overlay.display()
        ));
        return out;
    }
    out.push('\n');
    let width = resolved.keys().map(String::len).max().unwrap_or(0);
    for (key, value) in &resolved {
        out.push_str(&format!(
            "  {key:<width$}  {}  ({})\n",
            value.variant,
            source_label(&value.source),
        ));
    }
    out
}

/// Pure formatter for `/flags <key>`.
#[must_use]
pub fn render_one(flags: &FeatureFlags, key: &str) -> String {
    let value = flags.variant(key, "off");
    format!(
        "{key} = {} ({})",
        value.variant,
        source_label(&value.source)
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;
    use std::time::SystemTime;
    use tempfile::TempDir;
    use time::format_description::well_known::Rfc3339;
    use time::OffsetDateTime;

    fn fixture(
        cache_body: Option<&str>,
        overlay_body: Option<&str>,
    ) -> (TempDir, FeatureFlags, PathBuf, PathBuf) {
        let dir = TempDir::new().unwrap();
        let cache = dir.path().join("flags.json");
        let overlay = dir.path().join("flags.local.json");
        if let Some(body) = cache_body {
            fs::write(&cache, body).unwrap();
        }
        if let Some(body) = overlay_body {
            fs::write(&overlay, body).unwrap();
        }
        let now = SystemTime::from(
            OffsetDateTime::parse("2026-05-27T00:05:00Z", &Rfc3339)
                .expect("valid fixture timestamp"),
        );
        let flags = FeatureFlags::with_paths_and_clock(cache.clone(), overlay.clone(), move || now);
        (dir, flags, cache, overlay)
    }

    #[test]
    fn overview_lists_resolved_flags_with_sources() {
        let (_dir, flags, cache, overlay) = fixture(
            Some(
                r#"{"evaluated_at":"2026-05-27T00:00:00Z","context":{},"flags":{"agent.computer_use":{"variant":"on","source":"rollout"}}}"#,
            ),
            Some(r#"{"agent.background_commands": true}"#),
        );
        let out = render_overview(&flags, &cache, &overlay);
        assert!(out.contains("agent.computer_use"));
        assert!(out.contains("rollout"));
        assert!(out.contains("agent.background_commands"));
        assert!(out.contains("local override"));
        // Keys are listed in sorted order (background_commands before computer_use).
        let bg = out.find("agent.background_commands").unwrap();
        let computer = out.find("agent.computer_use").unwrap();
        assert!(bg < computer);
    }

    #[test]
    fn overview_explains_empty_state() {
        let (_dir, flags, cache, overlay) = fixture(None, None);
        let out = render_overview(&flags, &cache, &overlay);
        assert!(out.contains("no flags resolved"));
        assert!(out.contains("flags.local.json"));
    }

    #[test]
    fn render_one_falls_back_to_off_default() {
        let (_dir, flags, _cache, _overlay) = fixture(None, None);
        assert_eq!(render_one(&flags, "nope.flag"), "nope.flag = off (default)");
    }

    #[test]
    fn render_one_reads_overlay() {
        let (_dir, flags, _cache, _overlay) = fixture(None, Some(r#"{"x.y":"experimental"}"#));
        assert_eq!(
            render_one(&flags, "x.y"),
            "x.y = experimental (local override)"
        );
    }

    #[test]
    fn set_unset_clear_round_trip() {
        let dir = TempDir::new().unwrap();
        let cache = dir.path().join("flags.json");
        let overlay = dir.path().join("flags.local.json");

        let msg = set_override_at(&overlay, &["agent.x", "on"]).unwrap();
        assert!(msg.contains("Set local override agent.x = on"), "{msg}");
        set_override_at(&overlay, &["agent.y", "experimental"]).unwrap();

        // The written overrides resolve through the reader as local overrides.
        let flags = FeatureFlags::with_paths(cache.clone(), overlay.clone());
        assert_eq!(flags.variant("agent.x", "off").variant, "on");
        assert_eq!(flags.variant("agent.x", "off").source, FlagSource::Local);
        assert_eq!(flags.variant("agent.y", "off").variant, "experimental");

        // Unset one; the other survives.
        let msg = unset_override_at(&overlay, &["agent.x"]).unwrap();
        assert!(msg.contains("Removed local override agent.x"), "{msg}");
        let flags = FeatureFlags::with_paths(cache.clone(), overlay.clone());
        assert_eq!(flags.variant("agent.x", "off").source, FlagSource::Default);
        assert_eq!(flags.variant("agent.y", "off").source, FlagSource::Local);

        // Clear the rest.
        let msg = clear_overrides_at(&overlay).unwrap();
        assert!(msg.contains("Cleared 1 local override"), "{msg}");
        assert!(burin_feature_flags::read_local_overlay_map(&overlay)
            .unwrap()
            .is_empty());
    }

    #[test]
    fn set_preserves_other_overrides() {
        let dir = TempDir::new().unwrap();
        let overlay = dir.path().join("flags.local.json");
        fs::write(&overlay, r#"{ "kept.flag": true }"#).unwrap();
        set_override_at(&overlay, &["new.flag", "on"]).unwrap();
        let map = burin_feature_flags::read_local_overlay_map(&overlay).unwrap();
        assert!(map.contains_key("kept.flag"));
        assert!(map.contains_key("new.flag"));
    }

    #[test]
    fn unset_missing_and_clear_empty_are_noops() {
        let dir = TempDir::new().unwrap();
        let overlay = dir.path().join("flags.local.json");
        assert!(unset_override_at(&overlay, &["nope.flag"])
            .unwrap()
            .contains("nothing to unset"));
        assert!(clear_overrides_at(&overlay)
            .unwrap()
            .contains("No local overrides to clear"));
    }

    #[test]
    fn computer_command_writes_the_shared_harn_flag() {
        let dir = TempDir::new().unwrap();
        let overlay = dir.path().join("flags.local.json");
        let message = set_computer_use_at(&overlay, true).unwrap();
        assert!(message.contains("on for new sessions"));
        let map = burin_feature_flags::read_local_overlay_map(&overlay).unwrap();
        assert_eq!(map[COMPUTER_USE_FLAG], Value::String("on".to_string()));

        set_computer_use_at(&overlay, false).unwrap();
        let map = burin_feature_flags::read_local_overlay_map(&overlay).unwrap();
        assert_eq!(map[COMPUTER_USE_FLAG], Value::String("off".to_string()));
    }

    #[test]
    fn variants_object_projects_merged_variants_overlay_wins() {
        let (_dir, flags, _cache, _overlay) = fixture(
            Some(
                r#"{"evaluated_at":"2026-05-27T00:00:00Z","context":{},"flags":{"agent.a":{"variant":"on","source":"rollout"},"agent.b":{"variant":"low","source":"rollout"}}}"#,
            ),
            // Overlay flips agent.a off (wins over cache) and still names a flag that is gone.
            Some(r#"{"agent.a": false, "agent.stop_policy": "escalate_single"}"#),
        );
        let value = variants_object(&flags);
        let obj = value.as_object().expect("object");
        assert_eq!(obj.get("agent.a").and_then(Value::as_str), Some("off"));
        assert_eq!(obj.get("agent.b").and_then(Value::as_str), Some("low"));
        assert_eq!(
            obj.get("agent.stop_policy").and_then(Value::as_str),
            Some("escalate_single")
        );
        // A flag present in neither file is absent (harn resolves it to fallback).
        assert!(!obj.contains_key("agent.missing"));
    }

    #[test]
    fn variants_object_is_empty_object_when_no_flags() {
        let (_dir, flags, _cache, _overlay) = fixture(None, None);
        assert_eq!(variants_object(&flags), Value::Object(Map::new()));
    }

    #[test]
    fn inject_feature_flag_variants_always_sets_field() {
        // Even with no readable flags the field is present (an empty object), so
        // the pipeline can tell "host delivered no flags" from "never injected".
        let mut overlay = Map::new();
        inject_feature_flag_variants(&mut overlay);
        assert!(overlay.contains_key("feature_flag_variants"));
        assert!(overlay["feature_flag_variants"].is_object());
        assert!(overlay["feature_flag_requests"]["variants"].is_object());
        assert!(overlay["feature_flag_requests"]["valid"].is_boolean());
    }

    #[test]
    fn set_and_unset_reject_bad_arity() {
        let dir = TempDir::new().unwrap();
        let overlay = dir.path().join("flags.local.json");
        assert!(set_override_at(&overlay, &["only-key"]).is_err());
        assert!(set_override_at(&overlay, &[]).is_err());
        assert!(unset_override_at(&overlay, &[]).is_err());
        assert!(unset_override_at(&overlay, &["a", "b"]).is_err());
    }
}
