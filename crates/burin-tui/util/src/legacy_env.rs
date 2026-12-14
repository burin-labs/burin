//! Migration of Burin-owned configuration off Harn's reserved `HARN_`
//! environment namespace.
//!
//! Harn validates every `HARN_*` variable against its own registry and aborts
//! with `HARN-ENV-001` on an unknown name. Burin historically set several of its
//! own knobs there, and `scripts/install-tui.sh` exported `HARN_PIPELINE` into
//! user shell profiles, so those stale exports abort any `harn` invocation that
//! inherits them. Reading the legacy name is therefore not sufficient: it has to
//! leave this process's environment before a `harn` child can inherit it.

/// Burin-owned knobs that used to live under `HARN_`, paired with the name that
/// owns them now. Ordered longest-prefix-first so `HARN_PIPELINE_TESTS` is not
/// swallowed by the `HARN_PIPELINE` entry.
const MIGRATIONS: &[(&str, &str)] = &[
    ("HARN_PIPELINE_TESTS", "BURIN_PIPELINE_TESTS"),
    ("HARN_PIPELINE", "BURIN_PIPELINE"),
    ("HARN_PRECOMPILE", "BURIN_HARN_PRECOMPILE"),
    ("HARN_FETCH_FORCE", "BURIN_HARN_FETCH_FORCE"),
    ("HARN_FETCH_TOKEN", "BURIN_HARN_FETCH_TOKEN"),
    ("HARN_FETCH_UPDATE_PATH", "BURIN_HARN_FETCH_UPDATE_PATH"),
    (
        "HARN_RELEASE_ASSET_CACHE_DIR",
        "BURIN_HARN_RELEASE_ASSET_CACHE_DIR",
    ),
    ("HARN_RELEASE_ASSET_CACHE", "BURIN_HARN_RELEASE_ASSET_CACHE"),
];

/// Legacy names seen by [`migrate_legacy_harn_env`], recorded so a later
/// startup advisory can report them without threading a value through `main`.
static MIGRATED: std::sync::OnceLock<Vec<String>> = std::sync::OnceLock::new();

/// The legacy names [`migrate_legacy_harn_env`] moved, empty before it runs.
pub fn migrated_names() -> &'static [String] {
    MIGRATED.get().map(Vec::as_slice).unwrap_or(&[])
}

/// Move any legacy `HARN_*` Burin knob to its `BURIN_*` owner and unset the
/// legacy name. An already-set modern name wins; the legacy value is dropped
/// rather than overwriting an explicit choice.
///
/// Returns the legacy names that were present, so a caller can surface one
/// deprecation notice. Call once, before anything spawns a `harn` process.
pub fn migrate_legacy_harn_env() -> Vec<String> {
    let mut migrated = Vec::new();
    for (legacy, modern) in MIGRATIONS {
        let Ok(value) = std::env::var(legacy) else {
            continue;
        };
        let modern_unset = std::env::var(modern).is_ok_and(|v| v.trim().is_empty())
            || std::env::var(modern).is_err();
        if modern_unset && !value.trim().is_empty() {
            std::env::set_var(modern, &value);
        }
        std::env::remove_var(legacy);
        migrated.push((*legacy).to_string());
    }
    let _ = MIGRATED.set(migrated.clone());
    migrated
}

/// One user-facing line naming the stale exports, or `None` when the
/// environment is already clean.
pub fn deprecation_notice(migrated: &[String]) -> Option<String> {
    if migrated.is_empty() {
        return None;
    }
    Some(format!(
        "Ignoring {} left over from an older Burin install. \
         Harn reserves the HARN_ prefix and rejects unknown names, so Burin now uses the BURIN_ prefix. \
         Update your shell profile to avoid errors when you run harn directly.",
        migrated.join(", ")
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    // Serialized: these mutate process-global environment state.
    static GUARD: std::sync::Mutex<()> = std::sync::Mutex::new(());

    fn clear() {
        for (legacy, modern) in MIGRATIONS {
            std::env::remove_var(legacy);
            std::env::remove_var(modern);
        }
    }

    #[test]
    fn moves_legacy_value_to_modern_name_and_unsets_legacy() {
        let _g = GUARD.lock().unwrap_or_else(|e| e.into_inner());
        clear();
        std::env::set_var("HARN_PIPELINE", "/tmp/auto.harn");

        let migrated = migrate_legacy_harn_env();

        assert_eq!(migrated, vec!["HARN_PIPELINE".to_string()]);
        assert_eq!(
            std::env::var("BURIN_PIPELINE").as_deref(),
            Ok("/tmp/auto.harn")
        );
        // The whole point: a harn child must not inherit the rejected name.
        assert!(std::env::var("HARN_PIPELINE").is_err());
        clear();
    }

    #[test]
    fn explicit_modern_value_wins_over_legacy() {
        let _g = GUARD.lock().unwrap_or_else(|e| e.into_inner());
        clear();
        std::env::set_var("HARN_PIPELINE", "/tmp/legacy.harn");
        std::env::set_var("BURIN_PIPELINE", "/tmp/modern.harn");

        migrate_legacy_harn_env();

        assert_eq!(
            std::env::var("BURIN_PIPELINE").as_deref(),
            Ok("/tmp/modern.harn")
        );
        assert!(std::env::var("HARN_PIPELINE").is_err());
        clear();
    }

    #[test]
    fn clean_environment_reports_nothing() {
        let _g = GUARD.lock().unwrap_or_else(|e| e.into_inner());
        clear();
        assert!(migrate_legacy_harn_env().is_empty());
        assert!(deprecation_notice(&[]).is_none());
    }

    #[test]
    fn longer_prefix_is_not_swallowed() {
        let _g = GUARD.lock().unwrap_or_else(|e| e.into_inner());
        clear();
        std::env::set_var("HARN_PIPELINE_TESTS", "1");
        std::env::set_var("HARN_PIPELINE", "/tmp/auto.harn");

        migrate_legacy_harn_env();

        assert_eq!(std::env::var("BURIN_PIPELINE_TESTS").as_deref(), Ok("1"));
        assert_eq!(
            std::env::var("BURIN_PIPELINE").as_deref(),
            Ok("/tmp/auto.harn")
        );
        clear();
    }
}
