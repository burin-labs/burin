//! Persistence for the terminal app's display preferences: the bare `tui.*`
//! enum leaves in `~/.burin/config.json`.
//!
//! A display preference is a small closed enum a person picks once and the
//! terminal remembers — how dense the transcript is (`tui.transcriptDensity`),
//! how much chrome the status line shows (`tui.statusLine`). Every such leaf
//! has the same life: read at startup with every failure resolving to the
//! default, and written through the locked, atomic, delta-shaped subtree
//! update every other config writer uses, so a surface that does not know the
//! key exists cannot drop it when it rewrites the document.
//!
//! The leaves sit directly under `tui`, beside `tui.accessibilityMode`, and
//! never inside `tui.session`. That subtree is `SessionConfig`, which is
//! injected into pipelines as typed input; no `.harn` code has any business
//! knowing what a person is looking at.
//!
//! One module owns that life. A preference contributes only its leaf name and
//! its spelling ([`TuiPreference`]); the reading and writing are written
//! once. Before this existed the density leaf had its own copy of all of it,
//! and the status-line leaf was about to get a second, so the invariant "a
//! typo in the file gets you the default, never a refusal to start" would
//! have lived in two places that could drift.

use std::fmt::Debug;
use std::path::{Path, PathBuf};

use burin_tui_state::{StatusLineDetail, TranscriptDensity};

use crate::config_file::{self, ConfigFileError};
use crate::paths;

/// The block every display preference lives under.
const BLOCK: &str = "tui";

/// A closed-enum display preference persisted as `tui.<LEAF>`.
///
/// `Default` is the shipped behaviour, and it is what every read failure
/// resolves to. `as_str` and `parse` are the wire spelling and must round
/// trip; they must not change without a migration.
pub trait TuiPreference: Copy + Default + PartialEq + Debug {
    /// The leaf name under `tui`, as `spec/config-schema.json` lists it.
    const LEAF: &'static str;

    /// The persisted spelling.
    fn as_str(self) -> &'static str;

    /// Parse the persisted spelling, leniently.
    fn parse(raw: &str) -> Option<Self>;
}

impl TuiPreference for TranscriptDensity {
    const LEAF: &'static str = "transcriptDensity";

    fn as_str(self) -> &'static str {
        TranscriptDensity::as_str(self)
    }

    fn parse(raw: &str) -> Option<Self> {
        TranscriptDensity::parse(raw)
    }
}

impl TuiPreference for StatusLineDetail {
    const LEAF: &'static str = "statusLine";

    fn as_str(self) -> &'static str {
        StatusLineDetail::as_str(self)
    }

    fn parse(raw: &str) -> Option<Self> {
        StatusLineDetail::parse(raw)
    }
}

/// `~/.burin/config.json`, when a home directory resolves.
pub fn config_path() -> Option<PathBuf> {
    paths::burin_home().map(|home| home.join("config.json"))
}

/// Read the persisted value of `T`, defaulting to `T::default()`.
///
/// Every failure resolves to the default rather than to an error: a missing
/// file, an unreadable one, malformed JSON, or an unrecognised spelling. A
/// person whose config file has a typo in it gets the shipped behaviour, not
/// a refusal to start. Reading never repairs the file.
pub fn load<T: TuiPreference>(path: Option<&Path>) -> T {
    let Some(resolved) = path.map(Path::to_path_buf).or_else(config_path) else {
        return T::default();
    };
    let Ok(raw) = burin_tui_durable_file::read_to_string(&resolved) else {
        return T::default();
    };
    let Ok(parsed) = serde_json::from_str::<serde_json::Value>(&raw) else {
        return T::default();
    };
    parsed
        .get(BLOCK)
        .and_then(|tui| tui.get(T::LEAF))
        .and_then(serde_json::Value::as_str)
        .and_then(T::parse)
        .unwrap_or_default()
}

/// Persist `value` at `path` without disturbing unrelated config keys.
pub fn persist_at<T: TuiPreference>(
    value: T,
    path: Option<&Path>,
) -> Result<PathBuf, ConfigFileError> {
    let resolved = match path {
        Some(path) => path.to_path_buf(),
        None => config_path().ok_or_else(|| {
            config_file::missing_path_error("could not resolve ~/.burin/config.json")
        })?,
    };
    config_file::update_subtree(&resolved, &[BLOCK, T::LEAF], |leaf: &mut String| {
        *leaf = value.as_str().to_string();
    })?;
    Ok(resolved)
}

/// Persist `value` to the user's config, reporting the failure as a sentence
/// a caller can put in a notice.
pub fn persist<T: TuiPreference>(value: T) -> Result<PathBuf, String> {
    persist_at(value, None).map_err(|error| error.to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn write(dir: &TempDir, body: &str) -> PathBuf {
        let path = dir.path().join("config.json");
        std::fs::write(&path, body).expect("write config");
        path
    }

    /// Every leaf this module can write must have a row in the registry the
    /// help page and both surfaces' parity tests are held to.
    #[test]
    fn every_preference_leaf_is_listed_in_the_config_registry() {
        let registry = crate::config_schema::registry_leaf_paths(BLOCK);
        for leaf in [
            <TranscriptDensity as TuiPreference>::LEAF,
            <StatusLineDetail as TuiPreference>::LEAF,
        ] {
            let path = format!("{BLOCK}.{leaf}");
            assert!(
                registry.contains(&path),
                "{path} needs a row in spec/config-schema.json"
            );
        }
    }

    /// The shared life of a preference, exercised for each concrete leaf so a
    /// spelling that does not round trip names the type that broke it.
    fn exercise<T: TuiPreference>(all: &[T], chosen: T, unknown_spelling: &str) {
        let dir = TempDir::new().expect("tempdir");

        let absent = dir.path().join("absent.json");
        assert_eq!(load::<T>(Some(&absent)), T::default(), "missing file");

        let malformed = write(&dir, "{ this is not json");
        assert_eq!(load::<T>(Some(&malformed)), T::default(), "malformed json");

        let unknown = write(
            &dir,
            &format!(r#"{{"tui":{{"{}":"{unknown_spelling}"}}}}"#, T::LEAF),
        );
        assert_eq!(load::<T>(Some(&unknown)), T::default(), "unknown spelling");
        let raw = std::fs::read_to_string(&unknown).expect("read back");
        assert!(
            raw.contains(unknown_spelling),
            "reading must not silently repair the user's file"
        );

        let path = write(&dir, "{}");
        for value in all {
            persist_at(*value, Some(&path)).expect("persist");
            assert_eq!(load::<T>(Some(&path)), *value, "round trip {value:?}");
        }

        let shared = write(
            &dir,
            r#"{"tui":{"accessibilityMode":"auto","session":{"midTurnDelivery":"steer"}},"notifications":{"enabled":true}}"#,
        );
        persist_at(chosen, Some(&shared)).expect("persist");
        let doc: serde_json::Value =
            serde_json::from_str(&std::fs::read_to_string(&shared).expect("read")).expect("parse");
        assert_eq!(doc["tui"][T::LEAF], chosen.as_str());
        assert_eq!(doc["tui"]["accessibilityMode"], "auto");
        assert_eq!(doc["tui"]["session"]["midTurnDelivery"], "steer");
        assert_eq!(doc["notifications"]["enabled"], true);
    }

    #[test]
    fn transcript_density_has_the_shared_life() {
        exercise(
            &TranscriptDensity::ALL,
            TranscriptDensity::Minimal,
            "verbose",
        );
    }

    #[test]
    fn status_line_detail_has_the_shared_life() {
        exercise(
            &StatusLineDetail::ALL,
            StatusLineDetail::Simplified,
            "compact",
        );
    }

    /// Two preferences share one block. Writing one must not disturb the
    /// other, which is the whole reason the write is a subtree delta.
    #[test]
    fn writing_one_preference_leaves_the_other_alone() {
        let dir = TempDir::new().expect("tempdir");
        let path = write(&dir, "{}");
        persist_at(TranscriptDensity::Full, Some(&path)).expect("persist density");
        persist_at(StatusLineDetail::Simplified, Some(&path)).expect("persist status line");
        assert_eq!(
            load::<TranscriptDensity>(Some(&path)),
            TranscriptDensity::Full
        );
        assert_eq!(
            load::<StatusLineDetail>(Some(&path)),
            StatusLineDetail::Simplified
        );
    }
}
