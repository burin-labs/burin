//! Harn-owned, namespace-sharded project metadata for the Rust product host.
//!
//! The IDE, TUI, and headless surfaces share one disk contract:
//! `HARN_STATE_DIR/metadata/<namespace>/entries.json`. The outer document is
//! typed here; namespace fields remain JSON because each namespace owns its
//! own schema in Harn.

use std::collections::BTreeMap;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};

use burin_tui_protocol::{HostResponse, JSONRPC_INVALID_PARAMS};

use crate::private_file_transaction::{admission_expired, FileTransaction};

type Fields = Map<String, Value>;
type DirectoryEntries = BTreeMap<String, Fields>;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(untagged)]
enum GeneratedAt {
    Unix(f64),
    Iso8601(String),
}

const METADATA_DIRECTORY: &str = "metadata";
const SHARD_FILE: &str = "entries.json";
const LEGACY_FILE: &str = "directory-metadata.json";
static WRITE_LOCK: Mutex<()> = Mutex::new(());
/// Metadata is served synchronously by the TUI host responder. Cap SQLite lock
/// admission at 12 ms rather than importing the private credential store's
/// 120-second custody wait.
const TRANSACTION_WAIT: Duration = Duration::from_millis(12);
/// How long one save keeps trying while other programs hold or change the file.
const SAVE_WAIT: Duration = Duration::from_secs(3);
const SAVE_PAUSE: Duration = Duration::from_millis(5);

#[derive(Debug)]
enum MetadataError {
    Io {
        path: PathBuf,
        source: std::io::Error,
    },
    InvalidJson {
        path: PathBuf,
        source: serde_json::Error,
    },
    InvalidShape {
        path: PathBuf,
        detail: &'static str,
    },
}

impl fmt::Display for MetadataError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io { path, source } => write!(formatter, "{}: {source}", path.display()),
            Self::InvalidJson { path, source } => {
                write!(
                    formatter,
                    "{} contains invalid JSON: {source}",
                    path.display()
                )
            }
            Self::InvalidShape { path, detail } => {
                write!(
                    formatter,
                    "{} has invalid metadata shape: {detail}",
                    path.display()
                )
            }
        }
    }
}

impl std::error::Error for MetadataError {}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct NamespaceShard {
    #[serde(default = "current_version")]
    version: u32,
    namespace: String,
    #[serde(default = "filesystem_backend")]
    backend: String,
    #[serde(default = "unix_timestamp")]
    generated_at: GeneratedAt,
    #[serde(default)]
    entries: DirectoryEntries,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    files: Option<BTreeMap<String, Fields>>,
}

impl NamespaceShard {
    fn empty(namespace: &str) -> Self {
        Self {
            version: current_version(),
            namespace: namespace.to_string(),
            backend: filesystem_backend(),
            generated_at: unix_timestamp(),
            entries: BTreeMap::new(),
            files: None,
        }
    }
}

fn current_version() -> u32 {
    1
}
fn filesystem_backend() -> String {
    "filesystem".to_string()
}

fn unix_timestamp() -> GeneratedAt {
    GeneratedAt::Unix(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs_f64(),
    )
}

/// Where one project's metadata lives on disk.
///
/// The state root is resolved exactly once, here. Production resolves it from
/// the project root through [`burin_tui_util::paths::harn_state_dir`], which
/// honors an explicit `HARN_STATE_DIR`; that override is the product contract
/// and stays. Tests and other callers that already know the directory pin it
/// with [`MetadataStore::at_state_dir`], so nothing downstream re-reads the
/// environment and a process-wide override cannot fold independent stores
/// onto one file (bc#7637).
#[derive(Debug, Clone)]
pub(crate) struct MetadataStore {
    state_root: PathBuf,
    save_wait: Duration,
}

impl MetadataStore {
    /// The store a Burin host uses for `project_root`, honoring `HARN_STATE_DIR`.
    pub(crate) fn for_project(project_root: &Path) -> Self {
        Self::at_state_dir(burin_tui_util::paths::harn_state_dir(project_root))
    }

    /// A store rooted at an explicit Harn state directory; the environment is
    /// not consulted.
    pub(crate) fn at_state_dir(state_root: impl Into<PathBuf>) -> Self {
        Self {
            state_root: state_root.into(),
            save_wait: SAVE_WAIT,
        }
    }

    /// The scan's toolchain suggestions, keyed by their original project
    /// directory. Callers validate command names and executable paths before
    /// turning these untrusted observations into host capabilities.
    pub(crate) fn toolchain_language_servers(
        &self,
    ) -> Result<BTreeMap<String, Vec<Value>>, String> {
        let shard = load_shard(self, "toolchain").map_err(|error| error.to_string())?;
        Ok(shard
            .into_iter()
            .flat_map(|shard| shard.entries)
            .filter_map(|(directory, fields)| {
                fields
                    .get("languageServers")
                    .and_then(Value::as_array)
                    .map(|servers| (directory, servers.clone()))
            })
            .collect())
    }

    fn metadata_root(&self) -> PathBuf {
        self.state_root.join(METADATA_DIRECTORY)
    }

    fn legacy_path(&self) -> PathBuf {
        self.state_root.join(LEGACY_FILE)
    }

    fn shard_path(&self, namespace: &str) -> PathBuf {
        self.metadata_root()
            .join(namespace_component(namespace))
            .join(SHARD_FILE)
    }
}

fn namespace_component(namespace: &str) -> String {
    let mut encoded = String::new();
    for character in namespace.chars() {
        if character.is_ascii_alphanumeric() || matches!(character, '-' | '.' | '_') {
            encoded.push(character);
        } else {
            encoded.push_str(&format!("_{:02X}", character as u32));
        }
    }
    if encoded.is_empty() || matches!(encoded.as_str(), "." | "..") {
        "_".to_string()
    } else {
        encoded
    }
}

fn read_json(path: &Path) -> Result<Option<Value>, MetadataError> {
    let bytes = match burin_tui_durable_file::read(path) {
        Ok(bytes) => bytes,
        Err(source) if source.kind() == std::io::ErrorKind::NotFound => return Ok(None),
        Err(source) => {
            return Err(MetadataError::Io {
                path: path.to_path_buf(),
                source,
            })
        }
    };
    serde_json::from_slice(&bytes)
        .map(Some)
        .map_err(|source| MetadataError::InvalidJson {
            path: path.to_path_buf(),
            source,
        })
}

fn load_shard(
    store: &MetadataStore,
    namespace: &str,
) -> Result<Option<NamespaceShard>, MetadataError> {
    let path = store.shard_path(namespace);
    read_bytes(&path)?
        .map(|bytes| parse_shard(&bytes, &path, namespace))
        .transpose()
}

fn parse_shard(
    bytes: &[u8],
    path: &Path,
    namespace: &str,
) -> Result<NamespaceShard, MetadataError> {
    let shard: NamespaceShard =
        serde_json::from_slice(bytes).map_err(|source| MetadataError::InvalidJson {
            path: path.to_path_buf(),
            source,
        })?;
    if shard.namespace != namespace {
        return Err(MetadataError::InvalidShape {
            path: path.to_path_buf(),
            detail: "directory name and namespace field disagree",
        });
    }
    Ok(shard)
}

fn read_bytes(path: &Path) -> Result<Option<Vec<u8>>, MetadataError> {
    match burin_tui_durable_file::read(path) {
        Ok(bytes) => Ok(Some(bytes)),
        Err(source) if source.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(source) => Err(MetadataError::Io {
            path: path.to_path_buf(),
            source,
        }),
    }
}

/// Merge `change` into one namespace's file.
///
/// Waiting for the disk can take longer than another program waits for the
/// lock, so both waits happen without it. Inside the lock the save only checks
/// that the file is still the one it merged into, and renames the new one over
/// it. If the file changed meanwhile, it merges again.
fn update_shard(
    store: &MetadataStore,
    namespace: &str,
    change: impl Fn(&mut NamespaceShard),
) -> Result<(), MetadataError> {
    let path = store.shard_path(namespace);
    let file_error = |source: burin_tui_durable_file::Error| MetadataError::Io {
        path: path.clone(),
        source: std::io::Error::from(source),
    };
    let writer = burin_tui_durable_file::Replace::new(&path)
        .prepare()
        .map_err(file_error)?;
    let deadline = Instant::now() + store.save_wait;
    loop {
        let before = read_bytes(&path)?;
        let mut shard = match &before {
            Some(bytes) => parse_shard(bytes, &path, namespace)?,
            None => NamespaceShard::empty(namespace),
        };
        change(&mut shard);
        shard.generated_at = unix_timestamp();
        let mut body =
            serde_json::to_vec_pretty(&shard).map_err(|source| MetadataError::InvalidJson {
                path: path.clone(),
                source,
            })?;
        body.push(b'\n');

        let mut prepared = Some(writer.stage(&body).map_err(file_error)?);
        let published = loop {
            let attempt = with_file_transaction(&path, || {
                if read_bytes(&path)? != before {
                    return Ok(None);
                }
                let prepared = prepared.take().expect("a prepared file is published once");
                prepared.publish().map(Some).map_err(file_error)
            });
            match attempt {
                Err(MetadataError::Io { source, .. })
                    if admission_expired(&source).is_some() && Instant::now() < deadline =>
                {
                    std::thread::sleep(SAVE_PAUSE);
                }
                outcome => break outcome?,
            }
        };
        match published {
            Some(published) => return published.sync().map_err(file_error),
            None if Instant::now() < deadline => {}
            None => {
                return Err(MetadataError::Io {
                    path: path.clone(),
                    source: std::io::Error::new(
                        std::io::ErrorKind::TimedOut,
                        "other programs kept changing the file",
                    ),
                })
            }
        }
    }
}

fn with_file_transaction<T>(
    path: &Path,
    operation: impl FnOnce() -> Result<T, MetadataError>,
) -> Result<T, MetadataError> {
    FileTransaction::ordinary(path, TRANSACTION_WAIT).with_lock(operation, |source| {
        MetadataError::Io {
            path: path.to_path_buf(),
            source,
        }
    })
}

fn lineage(dir: &str) -> Vec<String> {
    let mut keys = vec![String::new(), ".".to_string()];
    let mut current = String::new();
    for component in dir
        .split('/')
        .filter(|part| !part.is_empty() && *part != ".")
    {
        if !current.is_empty() {
            current.push('/');
        }
        current.push_str(component);
        keys.push(current.clone());
    }
    keys
}

fn resolved_fields(shard: &NamespaceShard, dir: &str) -> Option<Value> {
    let mut resolved = Map::new();
    for key in lineage(dir) {
        if let Some(fields) = shard.entries.get(&key) {
            resolved.extend(fields.clone());
        }
    }
    (!resolved.is_empty()).then_some(Value::Object(resolved))
}

fn load_all_shards(store: &MetadataStore) -> Result<Vec<NamespaceShard>, MetadataError> {
    let root = store.metadata_root();
    let items = match std::fs::read_dir(&root) {
        Ok(items) => items,
        Err(source) if source.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(source) => return Err(MetadataError::Io { path: root, source }),
    };
    let mut shards = Vec::new();
    for item in items {
        let item = item.map_err(|source| MetadataError::Io {
            path: root.clone(),
            source,
        })?;
        if !item
            .file_type()
            .map_err(|source| MetadataError::Io {
                path: item.path(),
                source,
            })?
            .is_dir()
        {
            continue;
        }
        let path = item.path().join(SHARD_FILE);
        let Some(value) = read_json(&path)? else {
            continue;
        };
        let shard = serde_json::from_value(value)
            .map_err(|source| MetadataError::InvalidJson { path, source })?;
        shards.push(shard);
    }
    Ok(shards)
}

/// Convert either the old Rust direct map or Swift's legacy store envelope
/// into the canonical `namespace -> directory -> fields` projection.
fn legacy_namespaces(
    value: Value,
    path: &Path,
) -> Result<BTreeMap<String, DirectoryEntries>, MetadataError> {
    let root = value
        .as_object()
        .ok_or_else(|| MetadataError::InvalidShape {
            path: path.to_path_buf(),
            detail: "legacy root must be an object",
        })?;
    let (directories, swift_envelope) = match root.get("entries") {
        Some(entries) => (
            entries
                .as_object()
                .ok_or_else(|| MetadataError::InvalidShape {
                    path: path.to_path_buf(),
                    detail: "Swift legacy entries must be an object",
                })?,
            true,
        ),
        None => (root, false),
    };
    let mut result: BTreeMap<String, DirectoryEntries> = BTreeMap::new();
    for (directory, raw_metadata) in directories {
        let metadata = raw_metadata
            .as_object()
            .ok_or_else(|| MetadataError::InvalidShape {
                path: path.to_path_buf(),
                detail: "legacy directory entry must be an object",
            })?;
        let namespaces = if swift_envelope {
            metadata
                .get("namespaces")
                .and_then(Value::as_object)
                .ok_or_else(|| MetadataError::InvalidShape {
                    path: path.to_path_buf(),
                    detail: "Swift legacy directory entry is missing namespaces",
                })?
        } else {
            metadata
        };
        for (namespace, raw_fields) in namespaces {
            let fields = raw_fields
                .as_object()
                .ok_or_else(|| MetadataError::InvalidShape {
                    path: path.to_path_buf(),
                    detail: "legacy namespace fields must be an object",
                })?;
            result
                .entry(namespace.clone())
                .or_default()
                .insert(directory.clone(), fields.clone());
        }
    }
    Ok(result)
}

fn migrate_legacy(store: &MetadataStore) -> Result<(), MetadataError> {
    let path = store.legacy_path();
    if !path.exists() {
        return Ok(());
    }
    let _write_guard = WRITE_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    with_file_transaction(&path, || {
        let Some(value) = read_json(&path)? else {
            return Ok(());
        };
        for (namespace, entries) in legacy_namespaces(value, &path)? {
            update_shard(store, &namespace, |shard| {
                for (directory, fields) in &entries {
                    shard
                        .entries
                        .entry(directory.clone())
                        .or_insert_with(|| fields.clone());
                }
            })?;
        }
        std::fs::remove_file(&path).map_err(|source| MetadataError::Io {
            path: path.clone(),
            source,
        })
    })
}

fn get(store: &MetadataStore, dir: &str, namespace: &str) -> Result<Option<Value>, MetadataError> {
    migrate_legacy(store)?;
    Ok(load_shard(store, namespace)?
        .as_ref()
        .and_then(|shard| resolved_fields(shard, dir)))
}

fn get_all(store: &MetadataStore, dir: &str) -> Result<Option<Value>, MetadataError> {
    migrate_legacy(store)?;
    let mut resolved = Map::new();
    for shard in load_all_shards(store)? {
        if let Some(fields) = resolved_fields(&shard, dir) {
            resolved.insert(shard.namespace, fields);
        }
    }
    Ok((!resolved.is_empty()).then_some(Value::Object(resolved)))
}

fn set(
    store: &MetadataStore,
    dir: &str,
    namespace: &str,
    value: &Value,
) -> Result<(), MetadataError> {
    migrate_legacy(store)?;
    let fields = match value {
        Value::Object(fields) if !fields.is_empty() => fields.clone(),
        Value::String(text) => {
            Map::from_iter([(namespace.to_string(), Value::String(text.clone()))])
        }
        _ => return Ok(()),
    };
    let _write_guard = WRITE_LOCK
        .lock()
        .unwrap_or_else(|poisoned| poisoned.into_inner());
    update_shard(store, namespace, |shard| {
        let entry = shard.entries.entry(dir.to_string()).or_default();
        for (key, value) in &fields {
            if value.is_null() {
                entry.remove(key);
            } else {
                entry.insert(key.clone(), value.clone());
            }
        }
        if entry.is_empty() {
            shard.entries.remove(dir);
        }
    })
}

pub(crate) fn respond_get(project_root: &Path, args: &Value) -> HostResponse {
    respond_get_in(&MetadataStore::for_project(project_root), args)
}

fn respond_get_in(store: &MetadataStore, args: &Value) -> HostResponse {
    let dir = args.get("dir").and_then(Value::as_str).unwrap_or("");
    match args.get("namespace").and_then(Value::as_str) {
        Some("") => HostResponse::Err {
            code: JSONRPC_INVALID_PARAMS,
            message:
                "project.metadata_get namespace must not be empty; omit it to read all namespaces"
                    .to_string(),
        },
        Some(namespace) => match get(store, dir, namespace) {
            Ok(value) => HostResponse::Ok(value.unwrap_or(Value::Null)),
            Err(error) => error_response("read", error),
        },
        None => match get_all(store, dir) {
            Ok(value) => HostResponse::Ok(value.unwrap_or(Value::Null)),
            Err(error) => error_response("read", error),
        },
    }
}

pub(crate) fn respond_set(project_root: &Path, args: &Value) -> HostResponse {
    respond_set_in(&MetadataStore::for_project(project_root), args)
}

fn respond_set_in(store: &MetadataStore, args: &Value) -> HostResponse {
    let dir = args.get("dir").and_then(Value::as_str).unwrap_or("");
    let Some(namespace) = args.get("namespace").and_then(Value::as_str) else {
        return invalid_set_request("requires a non-empty namespace");
    };
    let Some(value) = args.get("value") else {
        return invalid_set_request("requires value");
    };
    if namespace.is_empty() {
        return invalid_set_request("requires a non-empty namespace");
    }
    match set(store, dir, namespace, value) {
        Ok(()) => HostResponse::Ok(Value::Null),
        Err(error) => error_response("write", error),
    }
}

fn invalid_set_request(detail: &str) -> HostResponse {
    HostResponse::Err {
        code: JSONRPC_INVALID_PARAMS,
        message: format!("project.metadata_set {detail}"),
    }
}

fn error_response(operation: &str, error: MetadataError) -> HostResponse {
    // Contention is the one failure a caller can act on by retrying, and the
    // bound says how long it is worth waiting. Anything else stays as-is.
    let contention = match &error {
        MetadataError::Io { source, .. } => admission_expired(source),
        _ => None,
    };
    let message = match contention {
        Some(_) => format!(
            "project metadata {operation} failed: another program kept the file in use; try again"
        ),
        None => format!("project metadata {operation} failed: {error}"),
    };
    HostResponse::Err {
        code: -32603,
        message,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    /// A store under its own temporary directory. Nothing in the process
    /// environment can redirect it, which is the property every test here
    /// depends on when the suite runs in parallel.
    fn isolated_store() -> (tempfile::TempDir, MetadataStore) {
        let temp = tempfile::tempdir().unwrap();
        let store = MetadataStore::at_state_dir(temp.path().join(".harn"));
        (temp, store)
    }

    #[test]
    fn cross_process_rust_writer() {
        let Ok(root) = std::env::var("BURIN_METADATA_INTEROP_ROOT") else {
            return;
        };
        let ready = std::env::var("BURIN_METADATA_INTEROP_READY").unwrap();
        let start = std::env::var("BURIN_METADATA_INTEROP_START").unwrap();
        for index in 0..32 {
            std::fs::write(format!("{ready}-{index}"), b"").unwrap();
            let start = format!("{start}-{index}");
            let deadline = std::time::Instant::now() + Duration::from_secs(60);
            while !Path::new(&start).exists() {
                assert!(
                    std::time::Instant::now() < deadline,
                    "timed out waiting for cross-process start gate"
                );
                std::thread::sleep(Duration::from_millis(10));
            }
            set(
                &MetadataStore::for_project(Path::new(&root)),
                &format!("crates/rust/{index}"),
                "facts",
                &json!({"writer": "rust"}),
            )
            .unwrap();
            std::fs::write(format!("{ready}-done-{index}"), b"").unwrap();
        }
    }

    #[test]
    fn reads_ide_shard_and_preserves_file_entries_on_write() {
        let (_temp, store) = isolated_store();
        let path = store.shard_path("build_gotchas");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        burin_tui_durable_file::replace_json(
            &path,
            &json!({
                "version": 1, "namespace": "build_gotchas", "backend": "filesystem",
                "generatedAt": "2026-08-24T12:00:00Z",
                "entries": {"scala": {"gotchas": ["use sbt"]}},
                "files": {"build.sbt": {"owner": "harn"}}
            }),
        )
        .unwrap();

        assert_eq!(
            get(&store, "scala/sub", "build_gotchas").unwrap(),
            Some(json!({"gotchas": ["use sbt"]}))
        );
        set(
            &store,
            "rust",
            "build_gotchas",
            &json!({"gotchas": ["use cargo"]}),
        )
        .unwrap();
        let saved: Value = serde_json::from_slice(&std::fs::read(path).unwrap()).unwrap();
        assert_eq!(saved["files"]["build.sbt"]["owner"], "harn");
        assert_eq!(saved["entries"]["scala"]["gotchas"][0], "use sbt");
        assert_eq!(saved["entries"]["rust"]["gotchas"][0], "use cargo");
    }

    #[test]
    fn migrates_rust_legacy_store_to_namespace_shards() {
        let (_temp, store) = isolated_store();
        let legacy = store.legacy_path();
        std::fs::create_dir_all(legacy.parent().unwrap()).unwrap();
        burin_tui_durable_file::replace_json(
            &legacy,
            &json!({
                "scala": {
                    "build_gotchas": {"gotchas": ["use sbt"]},
                    "test": {"framework": "scalatest"}
                }
            }),
        )
        .unwrap();

        let all = get_all(&store, "scala").unwrap().unwrap();
        assert_eq!(all["build_gotchas"]["gotchas"][0], "use sbt");
        assert_eq!(all["test"]["framework"], "scalatest");
        assert!(!legacy.exists());
        assert!(store.shard_path("build_gotchas").exists());
        assert!(store.shard_path("test").exists());
    }

    #[test]
    fn malformed_store_is_not_reported_as_empty() {
        let (_temp, store) = isolated_store();
        let path = store.shard_path("facts");
        std::fs::create_dir_all(path.parent().unwrap()).unwrap();
        std::fs::write(path, b"not json").unwrap();
        assert!(get(&store, "src", "facts").is_err());
    }

    #[test]
    fn concurrent_writes_preserve_sibling_directories() {
        use std::sync::{Arc, Barrier};

        let (_temp, store) = isolated_store();
        let store = Arc::new(store);
        let barrier = Arc::new(Barrier::new(17));
        let writers: Vec<_> = (0..16)
            .map(|index| {
                let store = Arc::clone(&store);
                let barrier = Arc::clone(&barrier);
                std::thread::spawn(move || {
                    barrier.wait();
                    set(
                        &store,
                        &format!("src/{index}"),
                        "facts",
                        &json!({"writer": index}),
                    )
                    .unwrap();
                })
            })
            .collect();
        barrier.wait();
        for writer in writers {
            writer.join().unwrap();
        }

        let saved: Value =
            serde_json::from_slice(&std::fs::read(store.shard_path("facts")).unwrap()).unwrap();
        assert_eq!(saved["entries"].as_object().unwrap().len(), 16);
    }

    /// The claim is which admission bound the metadata write path installs, not
    /// how long this machine took to run it. Timing the call could not tell a
    /// write that inherited the 120-second custody wait from a loaded machine,
    /// so the contended error now names the bound and the test reads it.
    #[test]
    fn contended_host_write_never_inherits_the_private_store_wait() {
        let (_temp, mut store) = isolated_store();
        store.save_wait = Duration::from_millis(50);
        let path = store.shard_path("facts");
        let holder_transaction = FileTransaction::ordinary(&path, Duration::from_secs(1));
        let held = burin_tui_util::test_gate::BlockedWork::new();
        let holder_gate = std::sync::Arc::clone(&held);
        let holder_path = path.clone();
        let holder = std::thread::spawn(move || {
            holder_transaction
                .with_lock(
                    || {
                        holder_gate.enter_and_block();
                        Ok::<(), MetadataError>(())
                    },
                    |source| MetadataError::Io {
                        path: holder_path.clone(),
                        source,
                    },
                )
                .unwrap();
        });
        held.await_entry();

        let error = set(&store, "src", "facts", &json!({"writer": "blocked"}))
            .expect_err("a held lock must not admit the metadata write");
        let response = respond_set_in(
            &store,
            &json!({
                "dir": "src",
                "namespace": "facts",
                "value": {"writer": "blocked"}
            }),
        );

        held.release();
        holder.join().unwrap();

        let MetadataError::Io { source, .. } = &error else {
            panic!("a contended write must fail as I/O, got {error:?}");
        };
        let bound = admission_expired(source).unwrap_or_else(|| {
            panic!("the contended write must report the admission bound it installed, got {source}")
        });
        assert_eq!(
            bound, TRANSACTION_WAIT,
            "metadata host write inherited a foreign custody wait instead of its own admission bound"
        );
        assert!(matches!(response, HostResponse::Err { code: -32603, .. }));
    }

    #[test]
    fn a_save_waits_for_a_program_that_lets_go_of_the_file() {
        let (_temp, store) = isolated_store();
        let path = store.shard_path("facts");
        let held = burin_tui_util::test_gate::BlockedWork::new();
        let holder = std::thread::spawn({
            let (held, path) = (std::sync::Arc::clone(&held), path.clone());
            move || {
                with_file_transaction(&path, || {
                    held.enter_and_block();
                    Ok(())
                })
                .unwrap()
            }
        });
        held.await_entry();
        let saver = std::thread::spawn({
            let store = store.clone();
            move || set(&store, "src", "facts", &json!({"writer": "waited"}))
        });
        // Longer than one try waits, so the save needs a second one.
        std::thread::sleep(TRANSACTION_WAIT * 4);
        assert!(!path.exists());
        held.release();
        holder.join().unwrap();

        saver.join().unwrap().unwrap();
        assert_eq!(
            get(&store, "src", "facts").unwrap(),
            Some(json!({"writer": "waited"}))
        );
    }

    /// The file changes after this save read it and before it replaces it.
    #[test]
    fn a_save_merges_again_when_the_file_changed_meanwhile() {
        let (_temp, store) = isolated_store();
        set(&store, "src", "facts", &json!({"first": 1})).unwrap();
        let other = store.clone();
        let merges = std::cell::Cell::new(0);
        update_shard(&store, "facts", |shard| {
            merges.set(merges.get() + 1);
            if merges.get() == 1 {
                // WRITE_LOCK isn't held here, so this is another program's save.
                set(&other, "src", "facts", &json!({"other": 2})).unwrap();
            }
            let fields = shard.entries.entry("src".to_string()).or_default();
            fields.insert("mine".to_string(), json!(3));
        })
        .unwrap();

        assert_eq!(merges.get(), 2);
        assert_eq!(
            get(&store, "src", "facts").unwrap(),
            Some(json!({"first": 1, "other": 2, "mine": 3}))
        );
        let left: Vec<_> = std::fs::read_dir(store.shard_path("facts").parent().unwrap())
            .unwrap()
            .map(|item| item.unwrap().file_name().into_string().unwrap())
            .filter(|name| name.contains(".tmp-"))
            .collect();
        assert!(left.is_empty(), "left behind: {left:?}");
    }

    #[test]
    fn namespace_component_matches_swift_contract() {
        assert_eq!(namespace_component("build_gotchas"), "build_gotchas");
        assert_eq!(namespace_component("a/b"), "a_2Fb");
        assert_eq!(namespace_component(""), "_");
        assert_eq!(namespace_component(".."), "_");
    }

    #[test]
    fn production_store_honors_an_explicit_state_dir_and_defaults_to_project_dot_harn() {
        // `for_project` is the one place the environment is read. Rather than
        // mutate this process's environment under parallel siblings, assert the
        // two resolutions it can make through the seam it delegates to.
        let project = tempfile::tempdir().unwrap();
        let store = MetadataStore::for_project(project.path());
        let expected = burin_tui_util::paths::harn_state_dir(project.path());
        assert_eq!(store.state_root, expected);
        if std::env::var_os("HARN_STATE_DIR").is_none_or(|raw| raw.is_empty()) {
            assert_eq!(store.state_root, project.path().join(".harn"));
        }
    }

    /// The issue's exact reproduction, run for real: this test binary again,
    /// filtered to this module, sixteen threads, with `HARN_STATE_DIR` pointing
    /// at one shared directory. Before the store seam the two multi-writer
    /// tests collapsed onto that directory and failed with a locked database
    /// and torn JSON. Now every test must pass AND the shared directory must
    /// stay empty, proving no test reached the ambient store.
    #[test]
    fn ambient_state_dir_does_not_reach_the_isolated_test_stores() {
        if std::env::var_os("BURIN_METADATA_AMBIENT_CHILD").is_some() {
            return;
        }
        let shared = tempfile::tempdir().unwrap();
        let output = std::process::Command::new(std::env::current_exe().unwrap())
            .args(["directory_metadata::tests::", "--test-threads=16"])
            .env("HARN_STATE_DIR", shared.path())
            .env("BURIN_METADATA_AMBIENT_CHILD", "1")
            .env_remove("BURIN_METADATA_INTEROP_ROOT")
            .output()
            .unwrap();
        let stdout = String::from_utf8_lossy(&output.stdout);
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert!(
            output.status.success(),
            "metadata tests must pass under an ambient HARN_STATE_DIR\n{stdout}\n{stderr}"
        );
        assert!(
            stdout.contains("test result: ok."),
            "the child must report a passing suite\n{stdout}"
        );
        let leaked: Vec<_> = std::fs::read_dir(shared.path())
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .collect();
        assert!(
            leaked.is_empty(),
            "an isolated test wrote into the ambient state directory: {leaked:?}"
        );
    }
}
