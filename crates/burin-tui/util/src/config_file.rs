//! Locked, typed mutations of Burin's shared JSON configuration documents.
//!
//! Every mutation holds a permanent sibling lock file while it reads the
//! latest complete root, updates one typed subtree, and atomically replaces the
//! document. The lock file is intentionally never deleted: deleting it can let
//! two processes lock different inodes for the same config path.

use std::ffi::OsString;
use std::fmt;
use std::fs::OpenOptions;
use std::io;
use std::path::{Path, PathBuf};

use burin_tui_durable_file::{Fault, Publication, Stage};
use serde::de::DeserializeOwned;
use serde::Serialize;
use serde_json::{Map, Value};

#[cfg(all(test, unix))]
#[path = "../../durable-file/tests/support/mod.rs"]
#[allow(dead_code)]
mod durable_fault;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConfigFileStage {
    ResolvePath,
    CreateDirectory,
    OpenLock,
    AcquireLock,
    ReadRoot,
    ValidateRoot,
    DecodeSubtree,
    EncodeSubtree,
    EncodeRoot,
    CreateTemp,
    WriteTemp,
    FlushTemp,
    ReplaceRoot,
    FlushDirectory,
}

#[derive(Debug)]
pub struct ConfigFileError {
    pub stage: ConfigFileStage,
    pub path: PathBuf,
    /// Whether the configuration mutation published bytes before failing.
    pub publication: Publication,
    detail: String,
}

impl ConfigFileError {
    fn new(stage: ConfigFileStage, path: &Path, detail: impl Into<String>) -> Self {
        Self {
            stage,
            path: path.to_path_buf(),
            publication: Publication::Unchanged,
            detail: detail.into(),
        }
    }

    fn from_io(stage: ConfigFileStage, path: &Path, error: io::Error) -> Self {
        Self::new(stage, path, error.to_string())
    }
}

impl fmt::Display for ConfigFileError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            f,
            "config transaction {:?} failed for {}: {}",
            self.stage,
            self.path.display(),
            self.detail
        )?;
        if self.publication == Publication::Applied {
            f.write_str("; replacement bytes were applied in the original directory")?;
        } else if self.publication == Publication::Indeterminate {
            f.write_str(
                "; the platform may have displaced the original file; inspect before retrying",
            )?;
        }
        Ok(())
    }
}

impl std::error::Error for ConfigFileError {}

/// The permanent advisory-lock path shared by Rust and Swift.
pub fn lock_path(path: &Path) -> PathBuf {
    let mut name = path
        .file_name()
        .map(OsString::from)
        .unwrap_or_else(|| OsString::from("config.json"));
    name.push(".lock");
    path.with_file_name(name)
}

/// Keeps the permanent document lock held until a domain transaction ends.
pub struct DocumentLock {
    _file: std::fs::File,
}

impl Drop for DocumentLock {
    fn drop(&mut self) {
        // Closing our handle alone leaves the lock held while a concurrently
        // spawned child still has the inherited open file description.
        let _ = self._file.unlock();
    }
}

/// Acquire before reading a shared document and retain through publication.
pub fn lock_document(path: &Path) -> Result<DocumentLock, ConfigFileError> {
    create_parent(path)?;
    let lock_path = lock_path(path);
    let lock = OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&lock_path)
        .map_err(|error| ConfigFileError::from_io(ConfigFileStage::OpenLock, &lock_path, error))?;
    lock.lock().map_err(|error| {
        ConfigFileError::from_io(ConfigFileStage::AcquireLock, &lock_path, error)
    })?;
    Ok(DocumentLock { _file: lock })
}

pub fn missing_path_error(detail: impl Into<String>) -> ConfigFileError {
    ConfigFileError::new(
        ConfigFileStage::ResolvePath,
        Path::new("config.json"),
        detail,
    )
}

pub fn read_subtree<T: DeserializeOwned>(
    path: &Path,
    key_path: &[&str],
) -> Result<Option<T>, ConfigFileError> {
    if key_path.is_empty() {
        return Err(ConfigFileError::new(
            ConfigFileStage::DecodeSubtree,
            path,
            "config subtree path must not be empty",
        ));
    }
    let root = read_root(path)?;
    subtree(&root, key_path, path)?
        .map(|value| {
            serde_json::from_value(value).map_err(|error| {
                ConfigFileError::new(ConfigFileStage::DecodeSubtree, path, error.to_string())
            })
        })
        .transpose()
}

/// The whole document as a JSON object, or an empty one when it does not exist.
pub fn read_document(path: &Path) -> Result<Map<String, Value>, ConfigFileError> {
    read_root(path)
}

/// Atomically replace a complete shared document under the same cross-process
/// lock and platform-specific replace semantics as typed config mutations.
///
/// This is the narrow owning seam for other canonical Burin JSON documents
/// whose bytes have already been validated by their domain module.
pub fn replace_document(path: &Path, body: &[u8]) -> Result<(), ConfigFileError> {
    let _lock = lock_document(path)?;
    write_atomic(path, body, Fault::None)
}

/// Mutate one typed subtree while holding the document's cross-process lock.
///
/// A missing document, missing intermediate object, or missing leaf starts from
/// `T::default()`. Existing malformed JSON, a non-object root/intermediate, or
/// an undecodable leaf is rejected without replacing the prior document.
pub fn update_subtree<T>(
    path: &Path,
    key_path: &[&str],
    mutate: impl FnOnce(&mut T),
) -> Result<T, ConfigFileError>
where
    T: Default + DeserializeOwned + Serialize,
{
    update_subtree_inner(path, key_path, mutate, Fault::None)
}

fn update_subtree_inner<T>(
    path: &Path,
    key_path: &[&str],
    mutate: impl FnOnce(&mut T),
    fault: Fault,
) -> Result<T, ConfigFileError>
where
    T: Default + DeserializeOwned + Serialize,
{
    try_update_subtree_inner(
        path,
        key_path,
        |value| {
            mutate(value);
            Ok(())
        },
        fault,
    )
}

fn try_update_subtree_inner<T>(
    path: &Path,
    key_path: &[&str],
    mutate: impl FnOnce(&mut T) -> Result<(), ConfigFileError>,
    fault: Fault,
) -> Result<T, ConfigFileError>
where
    T: Default + DeserializeOwned + Serialize,
{
    if key_path.is_empty() {
        return Err(ConfigFileError::new(
            ConfigFileStage::DecodeSubtree,
            path,
            "config subtree path must not be empty",
        ));
    }
    let _lock = lock_document(path)?;

    let mut root = read_root(path)?;
    let stored = subtree(&root, key_path, path)?;
    let mut value = stored
        .clone()
        .map(serde_json::from_value)
        .transpose()
        .map_err(|error| {
            ConfigFileError::new(ConfigFileStage::DecodeSubtree, path, error.to_string())
        })?
        .unwrap_or_default();
    let before = serde_json::to_value(&value).map_err(|error| {
        ConfigFileError::new(ConfigFileStage::EncodeSubtree, path, error.to_string())
    })?;
    mutate(&mut value)?;
    let after = serde_json::to_value(&value).map_err(|error| {
        ConfigFileError::new(ConfigFileStage::EncodeSubtree, path, error.to_string())
    })?;
    let mut merged = stored.unwrap_or_else(|| empty_container_like(&before));
    apply_typed_delta(&mut merged, &before, &after);
    insert_subtree(&mut root, key_path, merged, path)?;
    let body = serde_json::to_string_pretty(&Value::Object(root)).map_err(|error| {
        ConfigFileError::new(ConfigFileStage::EncodeRoot, path, error.to_string())
    })? + "\n";
    write_atomic(path, body.as_bytes(), fault)?;
    Ok(value)
}

fn empty_container_like(value: &Value) -> Value {
    match value {
        Value::Object(_) => Value::Object(Map::new()),
        Value::Array(_) => Value::Array(Vec::new()),
        _ => value.clone(),
    }
}

/// Apply only the fields changed by a typed mutation to the original raw JSON.
/// Unknown fields stay byte-semantically present, while known optional fields
/// removed by the mutation are removed from the raw object as well.
fn apply_typed_delta(raw: &mut Value, before: &Value, after: &Value) {
    if let (Value::Object(before), Value::Object(after)) = (before, after) {
        if !raw.is_object() {
            *raw = Value::Object(Map::new());
        }
        let raw = raw.as_object_mut().expect("raw object initialized above");
        for (key, before_value) in before {
            match after.get(key) {
                Some(after_value) => {
                    if let Some(raw_value) = raw.get_mut(key) {
                        apply_typed_delta(raw_value, before_value, after_value);
                    } else {
                        raw.insert(key.clone(), after_value.clone());
                    }
                }
                None => {
                    raw.remove(key);
                }
            }
        }
        for (key, after_value) in after {
            if !before.contains_key(key) {
                raw.insert(key.clone(), after_value.clone());
            }
        }
        return;
    }
    if let (Value::Array(before), Value::Array(after), Value::Array(raw)) =
        (before, after, &mut *raw)
    {
        if raw.len() == before.len() && before.len() == after.len() {
            for ((raw, before), after) in raw.iter_mut().zip(before).zip(after) {
                apply_typed_delta(raw, before, after);
            }
            return;
        }
        if raw.len() == before.len() {
            let prefix = before
                .iter()
                .zip(after)
                .take_while(|(before, after)| before == after)
                .count();
            let suffix = before[prefix..]
                .iter()
                .rev()
                .zip(after[prefix..].iter().rev())
                .take_while(|(before, after)| before == after)
                .count();
            let mut merged = Vec::with_capacity(after.len());
            for index in 0..prefix {
                let mut value = raw[index].clone();
                apply_typed_delta(&mut value, &before[index], &after[index]);
                merged.push(value);
            }
            merged.extend_from_slice(&after[prefix..after.len() - suffix]);
            for offset in (0..suffix).rev() {
                let before_index = before.len() - offset - 1;
                let after_index = after.len() - offset - 1;
                let mut value = raw[before_index].clone();
                apply_typed_delta(&mut value, &before[before_index], &after[after_index]);
                merged.push(value);
            }
            *raw = merged;
            return;
        }
    }
    if before != after {
        *raw = after.clone();
    }
}

fn create_parent(path: &Path) -> Result<(), ConfigFileError> {
    let Some(parent) = path
        .parent()
        .filter(|parent| !parent.as_os_str().is_empty())
    else {
        return Ok(());
    };
    std::fs::create_dir_all(parent)
        .map_err(|error| ConfigFileError::from_io(ConfigFileStage::CreateDirectory, parent, error))
}

fn read_root(path: &Path) -> Result<Map<String, Value>, ConfigFileError> {
    let raw = match burin_tui_durable_file::read_to_string(path) {
        Ok(raw) => raw,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(Map::new()),
        Err(error) => {
            return Err(ConfigFileError::from_io(
                ConfigFileStage::ReadRoot,
                path,
                error,
            ));
        }
    };
    let parsed = serde_json::from_str::<Value>(&raw).map_err(|error| {
        ConfigFileError::new(ConfigFileStage::ValidateRoot, path, error.to_string())
    })?;
    parsed.as_object().cloned().ok_or_else(|| {
        ConfigFileError::new(
            ConfigFileStage::ValidateRoot,
            path,
            "root must be a JSON object",
        )
    })
}

fn subtree(
    root: &Map<String, Value>,
    key_path: &[&str],
    path: &Path,
) -> Result<Option<Value>, ConfigFileError> {
    let mut current = root;
    for key in &key_path[..key_path.len() - 1] {
        let Some(value) = current.get(*key) else {
            return Ok(None);
        };
        current = value.as_object().ok_or_else(|| {
            ConfigFileError::new(
                ConfigFileStage::DecodeSubtree,
                path,
                format!("intermediate key {key:?} must be an object"),
            )
        })?;
    }
    Ok(current.get(key_path[key_path.len() - 1]).cloned())
}

fn insert_subtree(
    root: &mut Map<String, Value>,
    key_path: &[&str],
    value: Value,
    path: &Path,
) -> Result<(), ConfigFileError> {
    let mut current = root;
    for key in &key_path[..key_path.len() - 1] {
        let entry = current
            .entry((*key).to_string())
            .or_insert_with(|| Value::Object(Map::new()));
        current = entry.as_object_mut().ok_or_else(|| {
            ConfigFileError::new(
                ConfigFileStage::EncodeSubtree,
                path,
                format!("intermediate key {key:?} must be an object"),
            )
        })?;
    }
    current.insert(key_path[key_path.len() - 1].to_string(), value);
    Ok(())
}

/// Replace the whole document, atomically and durably.
///
/// The staging, flushing, and platform-specific replacement all belong to
/// `burin-tui-durable-file`; this maps its failure stages onto the vocabulary
/// a config transaction reports.
fn write_atomic(path: &Path, body: &[u8], fault: Fault) -> Result<(), ConfigFileError> {
    burin_tui_durable_file::Replace::new(path)
        .fault(fault)
        .bytes(body)
        .map_err(|error| {
            let mut mapped =
                ConfigFileError::new(config_stage(error.stage), &error.path, error.detail());
            mapped.publication = error.publication;
            mapped
        })
}

fn config_stage(stage: Stage) -> ConfigFileStage {
    match stage {
        Stage::CreateDirectory => ConfigFileStage::CreateDirectory,
        Stage::ReadExisting => ConfigFileStage::ReadRoot,
        Stage::Encode => ConfigFileStage::EncodeRoot,
        Stage::CreateTemp => ConfigFileStage::CreateTemp,
        Stage::WriteTemp => ConfigFileStage::WriteTemp,
        Stage::FlushTemp => ConfigFileStage::FlushTemp,
        Stage::Replace => ConfigFileStage::ReplaceRoot,
        Stage::FlushDirectory => ConfigFileStage::FlushDirectory,
    }
}

#[cfg(test)]
mod tests {
    #[cfg(unix)]
    #[test]
    fn config_mutation_reports_post_publication_failure() {
        use super::*;
        let Some(root) = std::env::var_os("BURIN_CONFIG_PUBLICATION_PROOF") else {
            let fixture = tempfile::tempdir().unwrap();
            let library = durable_fault::compile_library(fixture.path());
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "config_file::tests::config_mutation_reports_post_publication_failure",
                    "--nocapture",
                ])
                .env_clear()
                .env("PATH", std::env::var_os("PATH").unwrap_or_default())
                .env("BURIN_CONFIG_PUBLICATION_PROOF", fixture.path())
                .env("BURIN_PARENT_SWAP_ROOT", fixture.path())
                .env("BURIN_PARENT_SWAP_PHASE", "publication")
                .env(
                    if cfg!(target_os = "macos") {
                        "DYLD_INSERT_LIBRARIES"
                    } else {
                        "LD_PRELOAD"
                    },
                    library,
                )
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{}\n{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            assert!(String::from_utf8_lossy(&output.stdout).contains("config-publication-fired"));
            println!("{}", String::from_utf8_lossy(&output.stdout));
            return;
        };
        let root = PathBuf::from(root);
        std::fs::create_dir(root.join("parent")).unwrap();
        std::fs::create_dir(root.join("outside")).unwrap();
        let path = root.join("parent/proof.json");
        std::fs::write(&path, br#"{"keep":true,"notifications":"old"}"#).unwrap();
        std::fs::write(root.join("outside/proof.json"), b"outside sentinel").unwrap();
        let error = update_subtree(&path, &["notifications"], |value: &mut String| {
            *value = "new".into()
        })
        .unwrap_err();
        assert_eq!(
            std::fs::read(root.join("boundary-fired")).unwrap(),
            b"reached"
        );
        assert_eq!(error.stage, ConfigFileStage::FlushDirectory);
        assert_eq!(error.publication, Publication::Applied);
        assert!(error.to_string().contains("replacement bytes were applied"));
        let persisted: Value =
            serde_json::from_slice(&std::fs::read(root.join("displaced/proof.json")).unwrap())
                .unwrap();
        assert_eq!(
            persisted,
            serde_json::json!({"keep":true,"notifications":"new"})
        );
        assert_eq!(
            std::fs::read(root.join("outside/proof.json")).unwrap(),
            b"outside sentinel"
        );
        println!(
            "config-publication-fired stage={:?} actual_document={persisted}",
            error.stage
        );
    }

    use std::process::Command;
    use std::thread;
    use std::time::{Duration, Instant};

    use serde_json::json;
    use tempfile::TempDir;

    use super::*;
    use crate::{notification_config, session_config};

    const WORKER_ENV: &str = "BURIN_CONFIG_FILE_TEST_WORKER";
    const PATH_ENV: &str = "BURIN_CONFIG_FILE_TEST_PATH";
    const BARRIER_ENV: &str = "BURIN_CONFIG_FILE_TEST_BARRIER";

    #[test]
    fn document_lock_releases_while_a_duplicated_descriptor_survives() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        let guard = lock_document(&path).unwrap();
        // A child between fork and exec holds the same open file description.
        // Duplicating it makes that lifetime deterministic without a fork race.
        let inherited = guard._file.try_clone().unwrap();
        let competing = OpenOptions::new()
            .read(true)
            .write(true)
            .open(lock_path(&path))
            .unwrap();
        assert!(matches!(
            competing.try_lock(),
            Err(std::fs::TryLockError::WouldBlock)
        ));

        drop(guard);
        competing.try_lock().expect(
            "the completed transaction must release its lock despite an inherited descriptor",
        );
        drop(inherited);
    }

    #[test]
    fn typed_update_preserves_siblings() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            serde_json::to_vec(&json!({"keep": {"exact": [1, 2]}, "tui": {"theme": "dark"}}))
                .unwrap(),
        )
        .unwrap();

        let updated = update_subtree(&path, &["tui", "session"], |value: &mut String| {
            *value = "ready".to_string();
        })
        .unwrap();

        assert_eq!(updated, "ready");
        let root: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(root["keep"], json!({"exact": [1, 2]}));
        assert_eq!(root["tui"]["theme"], "dark");
        assert_eq!(root["tui"]["session"], "ready");
        assert_eq!(lock_path(&path), dir.path().join("config.json.lock"));
    }

    #[test]
    fn typed_update_preserves_unknown_fields_inside_typed_subtree() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        std::fs::write(
            &path,
            serde_json::to_vec(&json!({
                "notifications": {
                    "enabled": false,
                    "futureTopLevel": {"exact": [1, 2]},
                    "channels": {
                        "desktop": true,
                        "futureNested": "keep"
                    }
                }
            }))
            .unwrap(),
        )
        .unwrap();

        notification_config::update_at_path(&path, |config| {
            config.enabled = true;
            config.channels.bell = true;
        })
        .unwrap();

        let root: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(root["notifications"]["enabled"], true);
        assert_eq!(root["notifications"]["channels"]["bell"], true);
        assert_eq!(
            root["notifications"]["futureTopLevel"],
            json!({"exact": [1, 2]})
        );
        assert_eq!(root["notifications"]["channels"]["futureNested"], "keep");
    }

    #[test]
    fn typed_delta_preserves_unknown_array_fields_and_removes_known_optionals() {
        let mut raw = json!({
            "known": {"changed": false, "removed": "old", "future": "keep"},
            "items": [{"changed": false, "future": 42}]
        });
        let before = json!({
            "known": {"changed": false, "removed": "old"},
            "items": [{"changed": false}]
        });
        let after = json!({
            "known": {"changed": true},
            "items": [{"changed": true}]
        });

        apply_typed_delta(&mut raw, &before, &after);

        assert_eq!(
            raw,
            json!({
                "known": {"changed": true, "future": "keep"},
                "items": [{"changed": true, "future": 42}]
            })
        );
    }

    #[test]
    fn typed_delta_preserves_unchanged_array_edges_across_length_changes() {
        let cases = [
            (
                json!([{"id": "a", "future": 1}, {"id": "b", "future": 2}]),
                json!([{"id": "a"}, {"id": "b"}]),
                json!([{"id": "a"}, {"id": "b"}, {"id": "c"}]),
                json!([{"id": "a", "future": 1}, {"id": "b", "future": 2}, {"id": "c"}]),
            ),
            (
                json!([{"id": "a", "future": 1}, {"id": "b", "future": 2}]),
                json!([{"id": "a"}, {"id": "b"}]),
                json!([{"id": "a"}, {"id": "x"}, {"id": "b"}]),
                json!([{"id": "a", "future": 1}, {"id": "x"}, {"id": "b", "future": 2}]),
            ),
            (
                json!([{"id": "a", "future": 1}, {"id": "x", "future": 9}, {"id": "b", "future": 2}]),
                json!([{"id": "a"}, {"id": "x"}, {"id": "b"}]),
                json!([{"id": "a"}, {"id": "b"}]),
                json!([{"id": "a", "future": 1}, {"id": "b", "future": 2}]),
            ),
        ];

        for (mut raw, before, after, expected) in cases {
            apply_typed_delta(&mut raw, &before, &after);
            assert_eq!(raw, expected);
        }
    }

    #[cfg(unix)]
    #[test]
    fn atomic_write_creates_secure_file_and_preserves_existing_mode() {
        use std::os::unix::fs::PermissionsExt;

        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        update_subtree(&path, &["value"], |value: &mut bool| *value = true).unwrap();
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );

        std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o640)).unwrap();
        update_subtree(&path, &["value"], |value: &mut bool| *value = false).unwrap();
        assert_eq!(
            std::fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o640
        );
    }

    #[test]
    fn invalid_root_returns_typed_error_and_preserves_bytes() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        let before = b"{ not valid json";
        std::fs::write(&path, before).unwrap();

        let error = update_subtree(&path, &["notifications"], |value: &mut String| {
            *value = "ignored".to_string();
        })
        .unwrap_err();

        assert_eq!(error.stage, ConfigFileStage::ValidateRoot);
        assert_eq!(std::fs::read(&path).unwrap(), before);
    }

    #[test]
    fn empty_subtree_path_returns_typed_error() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");

        let error = update_subtree(&path, &[], |_: &mut String| {}).unwrap_err();

        assert_eq!(error.stage, ConfigFileStage::DecodeSubtree);
        assert!(!path.exists());
    }

    #[test]
    fn injected_write_and_replace_failures_preserve_document() {
        for (fault, stage) in [
            (Fault::WriteTemp, ConfigFileStage::WriteTemp),
            (Fault::Replace, ConfigFileStage::ReplaceRoot),
        ] {
            let dir = TempDir::new().unwrap();
            let path = dir.path().join("config.json");
            let before = br#"{"keep":true}"#;
            std::fs::write(&path, before).unwrap();

            let error = update_subtree_inner(
                &path,
                &["notifications"],
                |value: &mut String| *value = "new".to_string(),
                fault,
            )
            .unwrap_err();

            assert_eq!(error.stage, stage);
            assert_eq!(error.publication, Publication::Unchanged);
            assert_eq!(std::fs::read(&path).unwrap(), before);
            assert!(std::fs::read_dir(dir.path()).unwrap().all(|entry| {
                !entry
                    .unwrap()
                    .file_name()
                    .to_string_lossy()
                    .contains(".tmp-")
            }));
        }
    }

    #[test]
    fn lock_open_failure_preserves_document() {
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        let before = br#"{"keep":true}"#;
        std::fs::write(&path, before).unwrap();
        std::fs::create_dir(lock_path(&path)).unwrap();

        let error = update_subtree(&path, &["notifications"], |value: &mut String| {
            *value = "new".to_string();
        })
        .unwrap_err();

        assert_eq!(error.stage, ConfigFileStage::OpenLock);
        assert_eq!(std::fs::read(&path).unwrap(), before);
    }

    #[test]
    fn concurrent_process_worker() {
        let Ok(role) = std::env::var(WORKER_ENV) else {
            return;
        };
        let path = PathBuf::from(std::env::var_os(PATH_ENV).expect("worker config path"));
        let barrier = PathBuf::from(std::env::var_os(BARRIER_ENV).expect("worker barrier path"));
        let deadline = Instant::now() + Duration::from_secs(10);
        while !barrier.exists() {
            assert!(Instant::now() < deadline, "worker barrier timed out");
            thread::sleep(Duration::from_millis(1));
        }

        for _ in 0..40 {
            match role.as_str() {
                "accessibility" => {
                    update_subtree(
                        &path,
                        &["tui", "accessibilityMode"],
                        |value: &mut String| *value = "on".to_string(),
                    )
                    .unwrap();
                }
                "session-language" => {
                    session_config::update_at_path(&path, |config| {
                        config.conversation_language = Some("fr".to_string());
                    })
                    .unwrap();
                }
                "session-security" => {
                    session_config::update_at_path(&path, |config| {
                        config.security_mode = Some("strict".to_string());
                    })
                    .unwrap();
                }
                "notifications-enabled" => {
                    notification_config::update_at_path(&path, |config| config.enabled = true)
                        .unwrap();
                }
                "notifications-bell" => {
                    notification_config::update_at_path(&path, |config| {
                        config.channels.bell = true;
                    })
                    .unwrap();
                }
                "notifications-min-turn" => {
                    notification_config::update_at_path(&path, |config| {
                        config.min_turn_seconds = 42;
                    })
                    .unwrap();
                }
                other => panic!("unknown config worker role {other}"),
            }
            thread::yield_now();
        }
    }

    #[test]
    fn concurrent_processes_preserve_all_typed_updates_and_complete_reads() {
        if std::env::var_os(WORKER_ENV).is_some() {
            return;
        }
        let dir = TempDir::new().unwrap();
        let path = dir.path().join("config.json");
        let barrier = dir.path().join("go");
        std::fs::write(&path, br#"{"unrelated":{"keep":"exact"}}"#).unwrap();
        let executable = std::env::current_exe().unwrap();
        let roles = [
            "accessibility",
            "session-language",
            "session-security",
            "notifications-enabled",
            "notifications-bell",
            "notifications-min-turn",
        ];
        let mut children = roles
            .iter()
            .map(|role| {
                Command::new(&executable)
                    .args([
                        "--exact",
                        "config_file::tests::concurrent_process_worker",
                        "--nocapture",
                    ])
                    .env(WORKER_ENV, role)
                    .env(PATH_ENV, &path)
                    .env(BARRIER_ENV, &barrier)
                    // Its report would land in the middle of this program's own.
                    .stdout(std::process::Stdio::null())
                    .spawn()
                    .unwrap()
            })
            .collect::<Vec<_>>();
        std::fs::write(&barrier, b"go").unwrap();

        loop {
            let mut all_finished = true;
            for child in &mut children {
                if child.try_wait().unwrap().is_none() {
                    all_finished = false;
                }
            }
            let bytes = std::fs::read(&path).unwrap();
            serde_json::from_slice::<Value>(&bytes).expect("reader observed only complete JSON");
            if all_finished {
                break;
            }
            thread::yield_now();
        }
        for mut child in children {
            assert!(child.wait().unwrap().success());
        }

        let root: Value = serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(root["unrelated"], json!({"keep": "exact"}));
        assert_eq!(root["tui"]["accessibilityMode"], "on");
        assert_eq!(root["tui"]["session"]["conversationLanguage"], "fr");
        assert_eq!(root["tui"]["session"]["securityMode"], "strict");
        assert_eq!(root["notifications"]["enabled"], true);
        assert_eq!(root["notifications"]["channels"]["bell"], true);
        assert_eq!(root["notifications"]["minTurnSeconds"], 42);
    }
}
