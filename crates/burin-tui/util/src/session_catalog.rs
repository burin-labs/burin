//! Canonical persisted-session discovery for the Rust product surfaces.
//!
//! Harn owns the store schema, indexes, lifecycle, and typed metadata. Burin
//! projects that contract into product vocabulary; it never scans or parses
//! `.burin/conversations/*.json` as session truth.

use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};
use std::time::{Duration, Instant};

use crate::secret_redaction::redact_secrets_in_text;
use futures::executor::block_on;
use harn_session_store::{
    EventRedactor, ListFilter, ListOrder, ListSortKey, SearchFilter, SearchMode, SearchQuery,
    SearchResponse, SessionMeta, SessionStatus, SessionStore, SessionType, SharedEventRedactor,
    SqliteSessionStore, StoreContention, StoreError, StoreHooks, StoreResult, UpdateSession,
};
use serde_json::Value;

/// Burin owns credential-redaction policy; Harn owns the storage mechanism.
///
/// Harn deliberately keeps agent policy out of the storage crate, so the
/// canonical store applies only the policy its host installs — and
/// `SqliteSessionStore::open` installs `StoreHooks::default()`, whose
/// `redaction` is `None`. Every Burin opener must therefore go through
/// [`open_canonical_store`], or credentials reach the database in cleartext.
#[derive(Debug, Default)]
struct BurinEventRedactor;

impl BurinEventRedactor {
    fn redact_value(value: &mut Value) {
        match value {
            Value::String(text) => {
                let redacted = redact_secrets_in_text(text);
                if redacted != *text {
                    *text = redacted;
                }
            }
            Value::Array(items) => items.iter_mut().for_each(Self::redact_value),
            Value::Object(fields) => fields.values_mut().for_each(Self::redact_value),
            Value::Null | Value::Bool(_) | Value::Number(_) => {}
        }
    }
}

impl EventRedactor for BurinEventRedactor {
    fn redact_json_in_place(&self, value: &mut Value) {
        Self::redact_value(value);
    }

    /// The store re-applies the captured identity headers after this returns,
    /// so redacting every value here cannot change producer identity.
    fn redact_headers(&self, headers: &BTreeMap<String, String>) -> BTreeMap<String, String> {
        headers
            .iter()
            .map(|(name, value)| (name.clone(), redact_secrets_in_text(value)))
            .collect()
    }
}

/// Open the canonical session store with Burin's redaction policy installed.
///
/// The policy runs before hashing and signing on write, and again as defense
/// in depth on read, so both directions stay free of cleartext credentials.
pub fn open_canonical_store(database: impl AsRef<Path>) -> StoreResult<SqliteSessionStore> {
    let database = database.as_ref();
    open_with_lease_budget(
        || SqliteSessionStore::open_with_hooks(database, burin_store_hooks()),
        StoreOpenAdmission::Ordinary,
    )
}

/// Open the canonical store for exclusive maintenance, with the same policy.
///
/// Harn gates retention sweeps behind maintenance ownership: a store opened the
/// ordinary way answers `sweep_retention` with `MaintenanceRequired` rather than
/// mutating rows other writers hold open. The maintenance opener takes the
/// exclusive lease for the handle's lifetime, so a sweep contending with a live
/// session fails with typed contention instead of racing it.
///
/// This exists as its own function rather than a call to
/// `open_for_maintenance` because the plain maintenance opener installs
/// `StoreHooks::default()`, whose `redaction` is `None`. A sweep reads and
/// rewrites rows, so opening without Burin's redactor would move the one
/// operation that touches every stored session outside the credential policy
/// [`open_canonical_store`] exists to enforce.
pub fn open_canonical_store_for_maintenance(
    database: impl AsRef<Path>,
) -> StoreResult<SqliteSessionStore> {
    let database = database.as_ref();
    open_with_lease_budget(
        || SqliteSessionStore::open_for_maintenance_with_hooks(database, burin_store_hooks()),
        StoreOpenAdmission::Maintenance,
    )
}

enum StoreOpenAdmission {
    Ordinary,
    Maintenance,
}

/// Time source for the lease budget, so tests advance time instead of sleeping.
trait LeaseClock {
    fn now(&self) -> Instant;
    fn sleep(&mut self, duration: Duration);
}

struct SystemClock;

impl LeaseClock for SystemClock {
    fn now(&self) -> Instant {
        Instant::now()
    }

    fn sleep(&mut self, duration: Duration) {
        std::thread::sleep(duration);
    }
}

fn open_with_lease_budget(
    open: impl FnMut() -> StoreResult<SqliteSessionStore>,
    admission: StoreOpenAdmission,
) -> StoreResult<SqliteSessionStore> {
    open_with_lease_budget_on(open, admission, &mut SystemClock)
}

fn open_with_lease_budget_on(
    mut open: impl FnMut() -> StoreResult<SqliteSessionStore>,
    admission: StoreOpenAdmission,
    clock: &mut impl LeaseClock,
) -> StoreResult<SqliteSessionStore> {
    // An ordinary open's budget measures how long contention persists, so it
    // starts when the first contention is observed: a slow first open (a
    // loaded machine) must not spend it before the opener has seen the lease.
    // Maintenance keeps its budget from entry, so a sweep yields to live
    // sessions within a bounded time.
    let mut deadline = match admission {
        StoreOpenAdmission::Ordinary => None,
        StoreOpenAdmission::Maintenance => Some(clock.now() + SESSION_LEASE_BUDGET),
    };
    let mut backoff = Duration::from_millis(1);
    loop {
        let attempt = open();
        let retry = matches!(
            (&attempt, &admission),
            (
                Err(StoreError::Contention {
                    kind: StoreContention::MaintenanceActive,
                    ..
                }),
                _,
            ) | (
                Err(StoreError::Contention { .. }),
                StoreOpenAdmission::Maintenance
            )
        );
        if !retry {
            return attempt;
        }
        let deadline = *deadline.get_or_insert_with(|| clock.now() + SESSION_LEASE_BUDGET);
        if clock.now() >= deadline {
            return attempt;
        }
        clock.sleep(backoff.min(deadline.saturating_duration_since(clock.now())));
        backoff = (backoff * 2).min(Duration::from_millis(25));
    }
}

/// How long canonical openers wait out transient lease contention. Ordinary
/// opens retry only `MaintenanceActive`; maintenance retains its existing
/// typed-contention admission policy. Other failures return immediately.
///
/// The store types this contention as transient and says so in the message it
/// produces, but the opener took a single attempt, so a sweep that lost the
/// lease by a millisecond reported `Blocked` and removed nothing. Anything
/// actually worth reporting holds the lease for the length of a session, which
/// this budget cannot outwait, so a real blocker still reads as blocked. What
/// it does absorb is a momentary overlap. The holder of a contended lease is
/// not inferred from the error.
const SESSION_LEASE_BUDGET: Duration = Duration::from_millis(250);

/// The one place Burin's store policy is assembled, so both openers carry it.
fn burin_store_hooks() -> StoreHooks {
    StoreHooks {
        redaction: Some(Arc::new(BurinEventRedactor) as SharedEventRedactor),
        ..StoreHooks::default()
    }
}

pub const DEFAULT_SESSION_LIMIT: usize = 50;
pub const MAX_SESSION_LIMIT: usize = 200;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionCatalog {
    pub entries: Vec<SessionCatalogEntry>,
    /// Canonical rows are typed and validated at the Harn boundary, so there
    /// are no malformed filesystem artifacts for a Burin reader to skip.
    pub skipped: usize,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SessionCatalogEntry {
    pub id: String,
    pub short_id: String,
    pub title: Option<String>,
    pub created_at: Option<String>,
    pub updated_at: Option<String>,
    pub status: Option<String>,
    pub model: Option<String>,
    pub provider: Option<String>,
    /// Input plus output only. Harn session metadata has no cache fields, so
    /// this is not a billed total and the picker must not show it as one.
    pub token_count: Option<u64>,
    pub cost_usd_micros: Option<u64>,
    pub message_count: Option<usize>,
    pub last_run_record_path: Option<String>,
    pub parent_session_id: Option<String>,
    pub session_type: Option<String>,
    /// Path to the canonical project store, useful in diagnostics only.
    pub path: PathBuf,
}

/// Ancillary feedback and annotation projections still live below this path.
/// The directory is never consulted for session discovery or transcript reads.
pub fn conversations_dir(project_root: &str) -> PathBuf {
    Path::new(project_root).join(".burin").join("conversations")
}

/// Runtime-owned storage and derived-report capabilities for saved sessions.
pub struct SessionStoreBackend {
    pub database_path: fn(&Path) -> Option<PathBuf>,
    pub project_run_record: fn(&Path, &str) -> io::Result<Option<PathBuf>>,
}

static SESSION_STORE_BACKEND: OnceLock<SessionStoreBackend> = OnceLock::new();

/// Install the host's session-store owner, once at process start.
///
/// This crate links no Harn runtime, so it cannot ask Harn which store a run
/// writes to. The binary that does link Harn supplies that answer here, and
/// every reader below follows it instead of re-deriving the path.
pub fn install_session_store_backend(backend: SessionStoreBackend) {
    let _ = SESSION_STORE_BACKEND.set(backend);
}

/// The session database for `project_root`: Harn's selected store when a
/// resolver is installed, else the project-local default.
pub fn canonical_session_store_path(project_root: &str) -> PathBuf {
    let root = Path::new(project_root);
    SESSION_STORE_BACKEND
        .get()
        .and_then(|backend| (backend.database_path)(root))
        .unwrap_or_else(|| root.join(".harn").join("session-store.sqlite"))
}

/// Generate from recorded work through its runtime owner. Without that source,
/// require the session's linked artifact.
pub fn require_project_run_record(
    project_root: &str,
    session: &SessionCatalogEntry,
) -> io::Result<PathBuf> {
    let root = Path::new(project_root);
    let backend = SESSION_STORE_BACKEND
        .get()
        .filter(|_| session.message_count.is_some_and(|count| count > 0));
    let path = match backend {
        Some(backend) => (backend.project_run_record)(root, &session.id)?,
        None => session
            .last_run_record_path
            .as_deref()
            .map(|path| root.join(path)),
    }
    .ok_or_else(|| {
        io::Error::new(
            io::ErrorKind::NotFound,
            "The saved session has no recorded work.",
        )
    })?;
    if !path.is_file() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            format!(
                "run record for session {} does not exist: {}",
                session.id,
                path.display()
            ),
        ));
    }
    Ok(path)
}

/// Durable session attribute naming the run record projected for a session.
///
/// One constant, so the writer below and the reader in `entry_from_meta`
/// cannot drift into naming two different facts.
pub const LAST_RUN_RECORD_PATH_ATTRIBUTE: &str = "last_run_record_path";

/// Record that `run_record` is the run record Harn projected for `session_id`.
///
/// The party that materializes a record is the only one that knows where it
/// landed. Harn resolves its run root from `HARN_RUN_DIR`, from a persistent
/// state root, and from an isolated per-test attempt root, so a reader that
/// re-derives `<project>/.harn-runs` is right only while none of those apply.
/// Writing the measured path here lets the catalog answer that join from a
/// recorded fact instead of from a second copy of Harn's path policy.
fn link_run_record_at_store(
    database: &Path,
    session_id: &str,
    run_record: &Path,
) -> io::Result<()> {
    let store = open_canonical_store(database).map_err(store_error)?;
    let mut attributes = BTreeMap::new();
    attributes.insert(
        LAST_RUN_RECORD_PATH_ATTRIBUTE.to_string(),
        Value::String(run_record.to_string_lossy().into_owned()),
    );
    block_on(store.update(
        session_id,
        UpdateSession {
            attributes,
            ..UpdateSession::default()
        },
    ))
    .map(|_| ())
    .map_err(store_error)
}

/// Workspace identity: the canonical path, so one directory reached through
/// a symlink (`/tmp` vs `/private/tmp`) is one workspace. A path that does not
/// exist falls back to its lexical normalization.
pub fn workspace_identity(path: &Path) -> PathBuf {
    fs::canonicalize(path).unwrap_or_else(|_| lexical_normalize(path))
}

fn lexical_normalize(path: &Path) -> PathBuf {
    use std::path::Component;
    let mut out = PathBuf::new();
    for component in path.components() {
        match component {
            Component::CurDir => {}
            Component::ParentDir if out.file_name().is_some() => {
                out.pop();
            }
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// Whether a stored path spelling (as opened or resolved) names `project_root`.
/// The one comparison every ownership check uses.
pub fn same_workspace(stored: &str, project_root: &Path) -> bool {
    Path::new(stored) == project_root
        || workspace_identity(Path::new(stored)) == workspace_identity(project_root)
}

/// The `project_scope` spelling writers store: the workspace identity.
pub fn workspace_scope(project_root: &str) -> String {
    workspace_identity(Path::new(project_root))
        .to_string_lossy()
        .into_owned()
}

/// Sessions owned by `project_root`, in the caller's order.
///
/// The store's scope filter matches one exact string, so this queries the
/// as-given and the canonical spelling (at most two scoped queries) and merges
/// them. It never reads a row outside those two scopes.
fn list_in_workspace(
    store: &SqliteSessionStore,
    project_root: &str,
    filter: ListFilter,
) -> io::Result<Vec<SessionMeta>> {
    let mut spellings = vec![project_root.to_string()];
    let canonical = workspace_scope(project_root);
    if canonical != project_root {
        spellings.push(canonical);
    }
    let multiple = spellings.len() > 1;
    let mut merged: Vec<SessionMeta> = Vec::new();
    for spelling in spellings {
        let found = block_on(store.list(ListFilter {
            project_scope: Some(spelling),
            ..filter.clone()
        }))
        .map_err(store_error)?;
        for meta in found {
            if merged.iter().all(|known| known.id != meta.id) {
                merged.push(meta);
            }
        }
    }
    if multiple {
        merged.sort_by(|a, b| match filter.order {
            ListOrder::Ascending => a.updated_at_ms.cmp(&b.updated_at_ms),
            _ => b.updated_at_ms.cmp(&a.updated_at_ms),
        });
        if let Some(limit) = filter.limit {
            merged.truncate(limit);
        }
    }
    Ok(merged)
}

pub fn load_project_sessions(project_root: &str, limit: usize) -> io::Result<SessionCatalog> {
    let database = canonical_session_store_path(project_root);
    if !database.is_file() {
        return Ok(SessionCatalog {
            entries: Vec::new(),
            skipped: 0,
        });
    }
    let store = open_canonical_store(&database).map_err(store_error)?;
    let metas = list_in_workspace(
        &store,
        project_root,
        ListFilter {
            limit: Some(limit.clamp(1, MAX_SESSION_LIMIT)),
            sort_by: ListSortKey::UpdatedAt,
            order: ListOrder::Descending,
            ..ListFilter::default()
        },
    )?;
    let entries = metas
        .into_iter()
        .map(|meta| entry_from_meta(meta, database.clone()))
        .collect();
    Ok(SessionCatalog {
        entries,
        skipped: 0,
    })
}

/// Every user conversation in `session_id`'s fork tree: its top-most user
/// ancestor and all user descendants, however old. Subagent sessions are not
/// part of the tree.
pub fn load_session_family(
    project_root: &str,
    session_id: &str,
) -> io::Result<Vec<SessionCatalogEntry>> {
    const MAX_DEPTH: usize = 64;
    let database = canonical_session_store_path(project_root);
    if !database.is_file() {
        return Ok(Vec::new());
    }
    let store = open_canonical_store(&database).map_err(store_error)?;
    let describe = |id: &str| match block_on(store.describe(id)) {
        Ok(meta) => Ok(Some(meta)),
        Err(harn_session_store::StoreError::NotFound(_)) => Ok(None),
        Err(error) => Err(store_error(error)),
    };
    let is_user = |meta: &SessionMeta| meta.session_type != Some(SessionType::Subagent);
    let Some(current) = describe(session_id)?.filter(is_user) else {
        return Ok(Vec::new());
    };
    // The path from the root to this session is always kept, so a family
    // past the cap loses distant branches, never the switcher itself.
    let mut family = vec![current];
    for _ in 0..MAX_DEPTH {
        let Some(parent) = family[0].parent_session_id.clone() else {
            break;
        };
        match describe(&parent)?.filter(is_user) {
            Some(meta) if family.iter().all(|known| known.id != meta.id) => family.insert(0, meta),
            _ => break,
        }
    }
    let mut next = 0;
    while next < family.len() && family.len() < MAX_SESSION_LIMIT {
        let parent = family[next].id.clone();
        next += 1;
        let children = list_in_workspace(
            &store,
            project_root,
            ListFilter {
                parent_session_id: Some(parent),
                limit: Some(MAX_SESSION_LIMIT),
                ..ListFilter::default()
            },
        )?;
        for child in children.into_iter().filter(is_user) {
            if family.len() < MAX_SESSION_LIMIT && family.iter().all(|known| known.id != child.id) {
                family.push(child);
            }
        }
    }
    Ok(family
        .into_iter()
        .map(|meta| entry_from_meta(meta, database.clone()))
        .collect())
}

pub fn describe_project_session(
    project_root: &str,
    session_id: &str,
) -> io::Result<Option<SessionCatalogEntry>> {
    let database = canonical_session_store_path(project_root);
    describe_session_at_store(&database, session_id)
}

fn describe_session_at_store(
    database: &Path,
    session_id: &str,
) -> io::Result<Option<SessionCatalogEntry>> {
    if !database.is_file() {
        return Ok(None);
    }
    let store = open_canonical_store(database).map_err(store_error)?;
    match block_on(store.describe(session_id)) {
        Ok(meta) => Ok(Some(entry_from_meta(meta, database.to_path_buf()))),
        Err(harn_session_store::StoreError::NotFound(_)) => Ok(None),
        Err(error) => Err(store_error(error)),
    }
}

/// Inspect only the selected workspace's row in its captured physical store.
/// A shared database address never grants another workspace's session.
pub fn describe_project_session_at_store(
    database: &Path,
    project_root: &Path,
    session_id: &str,
) -> io::Result<Option<SessionCatalogEntry>> {
    match std::fs::metadata(database) {
        Ok(metadata) if metadata.is_file() => {}
        Ok(_) => {
            return Err(io::Error::new(
                io::ErrorKind::InvalidInput,
                "selected session store is not a file",
            ))
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
        Err(error) => return Err(error),
    }
    let store = open_canonical_store(database).map_err(store_error)?;
    let meta = match block_on(store.describe(session_id)) {
        Ok(meta) => meta,
        Err(harn_session_store::StoreError::NotFound(_)) => return Ok(None),
        Err(error) => return Err(store_error(error)),
    };
    let owned = |stored: &Option<String>| {
        stored
            .as_deref()
            .is_some_and(|stored| same_workspace(stored, project_root))
    };
    if !owned(&meta.project_scope) || !owned(&meta.cwd) {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "saved session does not belong to the selected workspace",
        ));
    }
    Ok(Some(entry_from_meta(meta, database.to_path_buf())))
}

/// Link only an admitted selected-workspace row at the captured address.
pub fn link_project_run_record_at_store(
    database: &Path,
    project_root: &Path,
    session_id: &str,
    run_record: &Path,
) -> io::Result<()> {
    if describe_project_session_at_store(database, project_root, session_id)?.is_none() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "saved session is missing",
        ));
    }
    link_run_record_at_store(database, session_id, run_record)
}

/// Measured one-shot usage projected by Harn from the recorded calls.
#[derive(Clone, Copy, Debug, Default)]
pub struct SessionRunUsage {
    pub input_tokens: Option<u64>,
    pub output_tokens: Option<u64>,
    pub cost_usd_micros: Option<u64>,
}

pub fn record_project_run_usage_at_store(
    database: &Path,
    project_root: &Path,
    session_id: &str,
    usage: SessionRunUsage,
) -> io::Result<()> {
    if describe_project_session_at_store(database, project_root, session_id)?.is_none() {
        return Err(io::Error::new(
            io::ErrorKind::NotFound,
            "saved session is missing",
        ));
    }
    let store = open_canonical_store(database).map_err(store_error)?;
    block_on(store.update(
        session_id,
        UpdateSession {
            usage_input: usage.input_tokens,
            usage_output: usage.output_tokens,
            usage_cost_usd_micros: usage.cost_usd_micros,
            ..UpdateSession::default()
        },
    ))
    .map(|_| ())
    .map_err(store_error)
}

pub fn search_project_session(
    project_root: &str,
    session_id: &str,
    query: &str,
    limit: usize,
) -> io::Result<Option<SearchResponse>> {
    let database = canonical_session_store_path(project_root);
    if !database.is_file() {
        return Ok(None);
    }
    let store = open_canonical_store(&database).map_err(store_error)?;
    // The session id pins the row; ownership is checked by workspace identity
    // because the store's scope filter matches one exact spelling.
    match block_on(store.describe(session_id)) {
        Ok(meta)
            if meta
                .project_scope
                .as_deref()
                .is_some_and(|stored| same_workspace(stored, Path::new(project_root))) => {}
        Ok(_) | Err(harn_session_store::StoreError::NotFound(_)) => return Ok(None),
        Err(error) => return Err(store_error(error)),
    }
    block_on(store.search(SearchQuery {
        query: query.to_string(),
        mode: SearchMode::Hybrid,
        filter: SearchFilter {
            session_id: Some(session_id.to_string()),
            ..SearchFilter::default()
        },
        limit: Some(limit),
    }))
    .map(Some)
    .map_err(store_error)
}

fn entry_from_meta(meta: SessionMeta, path: PathBuf) -> SessionCatalogEntry {
    let provider = meta
        .attributes
        .get("provider")
        .and_then(serde_json::Value::as_str)
        .map(str::to_string);
    let last_run_record_path = meta
        .attributes
        .get(LAST_RUN_RECORD_PATH_ATTRIBUTE)
        .and_then(serde_json::Value::as_str)
        .map(str::to_string)
        .or_else(|| projected_run_record_path(&path, &meta.id));
    SessionCatalogEntry {
        short_id: crate::session_identity::short_id(&meta.id),
        id: meta.id,
        title: meta.title,
        created_at: Some(meta.created_at),
        updated_at: Some(meta.updated_at),
        status: Some(status_name(meta.status, last_run_record_path.as_deref())),
        model: meta.model,
        provider,
        token_count: Some(meta.usage_input.saturating_add(meta.usage_output)),
        cost_usd_micros: Some(meta.usage_cost_usd_micros),
        message_count: Some(meta.event_count),
        last_run_record_path,
        parent_session_id: meta.parent_session_id,
        session_type: meta.session_type.map(session_type_name).map(str::to_string),
        path,
    }
}

/// Last resort for a record this process did not write, such as one a person
/// materialized with `harn runs report --from-session`.
///
/// This reads Harn's DEFAULT run-record layout and nothing else. Harn relocates
/// its run root whole when `HARN_RUN_DIR` is set, when a persistent state root
/// is active, or when an isolated test attempt owns the run. This function
/// cannot see any of those, and a relocated record therefore reads here as no
/// record at all. That is why the producer records the measured path through
/// [`link_run_record`]: this path is a guess and that one is a measurement.
///
/// Treat the guessed path as linked only when the completed file exists; an
/// interrupted write or failed projection must continue to read as "no run
/// record".
fn projected_run_record_path(database: &Path, session_id: &str) -> Option<String> {
    let project_root = database.parent()?.parent()?;
    let path = project_root
        .join(".harn-runs")
        .join(format!("{session_id}.json"));
    path.is_file().then(|| path.to_string_lossy().into_owned())
}

/// How a listed session ended.
///
/// A CLOSED SESSION IS NOT A VERDICT. `closed` says somebody shut the session,
/// which is not a claim about the work, and this used to report every closed
/// session as `completed`. Because the headless surface closes each one-shot
/// session when its turn settles, every finished headless run listed as
/// `completed` — including runs that timed out, were stopped by policy, or
/// produced no response. A person scanning their sessions could not tell a run
/// that finished from one that was cut off.
///
/// harn#8167 removed the same inference from the run-record projection, and
/// this is the surviving copy of it one layer up. The run record is the owner
/// of that question, so ask it rather than deriving a second answer here: it
/// consults the loop's typed terminal first and the runtime's own final status
/// after, and it reports `unknown` when nothing recorded how the run ended.
///
/// A closed session with no readable record stays `unknown` for the same
/// reason. Substituting `completed` there is the defect this removes.
fn status_name(status: SessionStatus, run_record: Option<&str>) -> String {
    match status {
        SessionStatus::Open => "open".to_string(),
        SessionStatus::Closed => {
            run_record_status(run_record).unwrap_or_else(|| "unknown".to_string())
        }
        SessionStatus::SoftDeleted => "soft_deleted".to_string(),
        SessionStatus::HardDeleted => "hard_deleted".to_string(),
    }
}

/// The status Harn's run-record projection published for this session.
///
/// Every failure to read one is the same answer: this catalog has no evidence
/// of how the run ended. An unreadable, unparseable, or status-less record is
/// not a finished run, so each falls through to the caller's `unknown` rather
/// than inventing a verdict from the file's mere existence.
fn run_record_status(path: Option<&str>) -> Option<String> {
    let record: serde_json::Value = serde_json::from_slice(&fs::read(path?).ok()?).ok()?;
    record
        .get("status")?
        .as_str()
        .map(str::trim)
        .filter(|status| !status.is_empty())
        .map(str::to_string)
}

fn session_type_name(session_type: SessionType) -> &'static str {
    match session_type {
        SessionType::User => "user",
        SessionType::Subagent => "subagent",
        SessionType::Scheduled => "scheduled",
    }
}

fn store_error(error: harn_session_store::StoreError) -> io::Error {
    io::Error::other(format!("canonical Harn session store: {error}"))
}

#[cfg(test)]
#[path = "session_store_admission_tests.rs"]
mod admission_tests;

#[cfg(test)]
mod tests {
    use super::*;
    use harn_session_store::{AppendEvent, CreateSession, SessionEventKind, SessionStore};

    #[test]
    fn catalog_reads_only_the_canonical_harn_store() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        let legacy = conversations_dir(&project);
        std::fs::create_dir_all(&legacy).expect("legacy directory");
        std::fs::write(
            legacy.join("legacy.json"),
            r#"{"id":"legacy","title":"must not surface"}"#,
        )
        .expect("legacy fixture");

        let database = canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().expect("state dir")).expect("state dir");
        let store = open_canonical_store(&database).expect("store");
        block_on(store.create(CreateSession {
            id: Some("canonical".to_string()),
            title: Some("Canonical".to_string()),
            project_scope: Some(project.clone()),
            session_type: Some(SessionType::User),
            usage_cost_usd_micros: 42_000,
            ..CreateSession::default()
        }))
        .expect("session");

        let catalog = load_project_sessions(&project, 50).expect("catalog");
        assert_eq!(catalog.skipped, 0);
        assert_eq!(catalog.entries.len(), 1);
        assert_eq!(catalog.entries[0].id, "canonical");
        assert_eq!(catalog.entries[0].title.as_deref(), Some("Canonical"));
        assert_eq!(catalog.entries[0].cost_usd_micros, Some(42_000));
    }

    #[cfg(unix)]
    #[test]
    fn a_workspace_reached_through_a_symlink_reopens_its_sessions_either_way() {
        let root = tempfile::tempdir().expect("root");
        let real = root.path().join("real");
        std::fs::create_dir_all(&real).expect("real");
        let link = root.path().join("link");
        std::os::unix::fs::symlink(&real, &link).expect("symlink");
        let database = root.path().join("session-store.sqlite");
        let store = open_canonical_store(&database).expect("store");
        let create = |id: &str, spelling: &Path| {
            let spelling = spelling.to_string_lossy().into_owned();
            block_on(store.create(CreateSession {
                id: Some(id.to_string()),
                project_scope: Some(workspace_scope(&spelling)),
                cwd: Some(spelling),
                session_type: Some(SessionType::User),
                ..CreateSession::default()
            }))
            .expect("session");
        };
        create("as-opened", &link);
        create("resolved", &real);
        for spelling in [&link, &real] {
            for id in ["as-opened", "resolved"] {
                let entry = describe_project_session_at_store(&database, spelling, id)
                    .expect("owned through either spelling");
                assert_eq!(entry.expect("present").id, id);
            }
        }
        let other = root.path().join("other");
        std::fs::create_dir_all(&other).expect("other");
        assert!(describe_project_session_at_store(&database, &other, "resolved").is_err());
        // Listing resolves both spellings, whichever one the caller holds.
        let listing = |spelling: &Path| {
            let mut ids: Vec<_> =
                list_in_workspace(&store, &spelling.to_string_lossy(), ListFilter::default())
                    .expect("list")
                    .into_iter()
                    .map(|meta| meta.id)
                    .collect();
            ids.sort();
            ids
        };
        create("foreign", &other);
        // Writers store the canonical scope; a reader holding either spelling
        // finds both rows and never a foreign workspace's.
        assert_eq!(listing(&link), ["as-opened", "resolved"]);
        assert_eq!(listing(&real), ["as-opened", "resolved"]);
        assert_eq!(listing(&other), ["foreign"]);
    }

    #[test]
    fn unreported_usage_keeps_existing_metadata_but_measured_zero_replaces_it() {
        let root = tempfile::tempdir().unwrap();
        let workspace = root.path().canonicalize().unwrap();
        let project = workspace.to_string_lossy().into_owned();
        let database = canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().unwrap()).unwrap();
        let store = open_canonical_store(&database).unwrap();
        block_on(store.create(CreateSession {
            id: Some("usage".into()),
            project_scope: Some(project.clone()),
            cwd: Some(project),
            usage_input: 10,
            usage_output: 4,
            usage_cost_usd_micros: 123,
            ..CreateSession::default()
        }))
        .unwrap();
        record_project_run_usage_at_store(
            &database,
            &workspace,
            "usage",
            SessionRunUsage::default(),
        )
        .unwrap();
        let unchanged = block_on(store.describe("usage")).unwrap();
        assert_eq!(
            (
                unchanged.usage_input,
                unchanged.usage_output,
                unchanged.usage_cost_usd_micros
            ),
            (10, 4, 123)
        );
        record_project_run_usage_at_store(
            &database,
            &workspace,
            "usage",
            SessionRunUsage {
                input_tokens: Some(0),
                output_tokens: Some(0),
                cost_usd_micros: Some(0),
            },
        )
        .unwrap();
        let measured = block_on(store.describe("usage")).unwrap();
        assert_eq!(
            (
                measured.usage_input,
                measured.usage_output,
                measured.usage_cost_usd_micros
            ),
            (0, 0, 0)
        );
    }

    #[test]
    fn missing_store_is_an_empty_catalog_without_creating_state() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        assert!(load_project_sessions(&project, 50)
            .expect("catalog")
            .entries
            .is_empty());
        assert!(!canonical_session_store_path(&project).exists());
    }

    #[test]
    fn catalog_links_only_a_completed_projected_run_record() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        let database = canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().expect("state dir")).expect("state dir");
        let store = open_canonical_store(&database).expect("store");
        block_on(store.create(CreateSession {
            id: Some("projected".to_string()),
            project_scope: Some(project.clone()),
            ..CreateSession::default()
        }))
        .expect("session");

        let before = load_project_sessions(&project, 50).expect("catalog before record");
        assert_eq!(before.entries[0].last_run_record_path, None);

        let path = root.path().join(".harn-runs/projected.json");
        std::fs::create_dir_all(path.parent().expect("run directory")).expect("run directory");
        std::fs::write(&path, "{\"_type\":\"run\"}").expect("projected record");

        let after = load_project_sessions(&project, 50).expect("catalog after record");
        assert_eq!(
            after.entries[0].last_run_record_path.as_deref(),
            Some(path.to_string_lossy().as_ref())
        );
    }

    /// A recorded run-record path is answered as given, wherever it points.
    ///
    /// This pins the half of bc#8966 that was already true, and says so: the
    /// reader has always preferred a stored attribute over its own guess. The
    /// defect was that nothing ever stored one, so the guess was the only
    /// answer and it only knew `<project>/.harn-runs`. The falsifier for that
    /// is in the headless materializer, which is the writer.
    ///
    /// What this holds still is the contract that writer depends on, with the
    /// record deliberately outside the project so the guess cannot produce this
    /// answer by accident.
    #[test]
    fn a_recorded_run_record_outside_the_project_is_still_linked() {
        let root = tempfile::tempdir().expect("root");
        let runs = tempfile::tempdir().expect("run root");
        let project = root.path().to_string_lossy().into_owned();
        let database = canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().expect("state dir")).expect("state dir");
        let store = open_canonical_store(&database).expect("store");
        block_on(store.create(CreateSession {
            id: Some("relocated".to_string()),
            project_scope: Some(project.clone()),
            cwd: Some(project.clone()),
            ..CreateSession::default()
        }))
        .expect("session");

        let before = load_project_sessions(&project, 50).expect("catalog before record");
        assert_eq!(before.entries[0].last_run_record_path, None);

        let path = runs.path().join("relocated.json");
        std::fs::write(&path, "{\"_type\":\"run\",\"status\":\"completed\"}").expect("record");
        link_project_run_record_at_store(&database, Path::new(&project), "relocated", &path)
            .expect("record the measured path");

        let after = load_project_sessions(&project, 50).expect("catalog after record");
        assert_eq!(
            after.entries[0].last_run_record_path.as_deref(),
            Some(path.to_string_lossy().as_ref())
        );
        // Nothing was written under the project's default run directory, so the
        // assertion above cannot be satisfied by the guess this replaces.
        assert!(!root.path().join(".harn-runs").exists());
    }

    #[test]
    fn project_search_uses_the_canonical_index() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        let database = canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().expect("state dir")).expect("state dir");
        let store = open_canonical_store(&database).expect("store");
        block_on(store.create(CreateSession {
            id: Some("searchable".to_string()),
            project_scope: Some(project.clone()),
            ..CreateSession::default()
        }))
        .expect("session");
        block_on(store.append(
            "searchable",
            AppendEvent::new(
                SessionEventKind::Message,
                serde_json::json!({"text": "canonical transcript needle"}),
            ),
        ))
        .expect("event");

        let response = search_project_session(&project, "searchable", "needle", 10)
            .expect("search")
            .expect("store");
        assert_eq!(response.hits.len(), 1);
        assert_eq!(response.hits[0].session_id, "searchable");
    }

    #[test]
    fn unused_launch_seed_closes_but_used_session_stays_open() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        crate::conversation_store::persist_interactive_session_open(
            &project,
            &crate::conversation_store::InteractiveConversationSeed {
                session_id: "sess-empty",
                parent_session_id: None,
                title: None,
                provider: "openai",
                model: "gpt",
                source: "tui",
            },
        )
        .expect("seed empty");
        crate::conversation_store::persist_interactive_session_open(
            &project,
            &crate::conversation_store::InteractiveConversationSeed {
                session_id: "sess-used",
                parent_session_id: None,
                title: Some("used"),
                provider: "openai",
                model: "gpt",
                source: "tui",
            },
        )
        .expect("seed used");
        let used_store =
            open_canonical_store(canonical_session_store_path(&project)).expect("used store");
        block_on(used_store.append(
            "sess-used",
            AppendEvent::new(
                SessionEventKind::Message,
                serde_json::json!({"text": "first turn"}),
            ),
        ))
        .expect("used turn");

        crate::conversation_store::close_unused_interactive_session(&project, "sess-empty")
            .expect("close empty");
        crate::conversation_store::close_unused_interactive_session(&project, "sess-used")
            .expect("keep used");

        let store = open_canonical_store(canonical_session_store_path(&project)).expect("store");
        assert!(matches!(
            block_on(store.describe("sess-empty")),
            Err(harn_session_store::StoreError::NotFound(_))
        ));
        let used = block_on(store.describe("sess-used")).expect("used meta");
        assert_eq!(used.status, harn_session_store::SessionStatus::Open);
        assert!(used.event_count > 0);
    }

    /// Seed one closed session, optionally with a run record carrying `status`.
    fn closed_session_with_record(status: Option<&str>) -> (tempfile::TempDir, String) {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        let database = canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().expect("state dir")).expect("state dir");
        let store = open_canonical_store(&database).expect("store");
        block_on(store.create(CreateSession {
            id: Some("sess-run".to_string()),
            project_scope: Some(project.clone()),
            session_type: Some(SessionType::User),
            ..CreateSession::default()
        }))
        .expect("session");
        if let Some(status) = status {
            let runs = root.path().join(".harn-runs");
            std::fs::create_dir_all(&runs).expect("runs dir");
            std::fs::write(
                runs.join("sess-run.json"),
                serde_json::json!({"_type": "run", "id": "sess-run", "status": status}).to_string(),
            )
            .expect("run record");
        }
        block_on(store.close("sess-run")).expect("close the session");
        (root, project)
    }

    /// THE FALSIFIER for bc#8362. A run that did not finish must not be listed
    /// as finished. Closing the session is not evidence of a finish, and this
    /// listed every closed session as `completed` regardless of outcome.
    #[test]
    fn a_run_that_did_not_finish_is_not_listed_as_completed() {
        let (_root, project) = closed_session_with_record(Some("failed"));
        let catalog = load_project_sessions(&project, 50).expect("catalog");
        assert_eq!(catalog.entries[0].status.as_deref(), Some("failed"));
    }

    /// DIRECTION CONTROL. A run that did finish must still say so, or the fix
    /// passes by making every entry uniformly pessimistic, which is the same
    /// defect pointing the other way.
    #[test]
    fn a_run_that_finished_is_still_listed_as_completed() {
        let (_root, project) = closed_session_with_record(Some("completed"));
        let catalog = load_project_sessions(&project, 50).expect("catalog");
        assert_eq!(catalog.entries[0].status.as_deref(), Some("completed"));
    }

    /// A closed session with no run record has no evidence either way, so it
    /// reports `unknown` rather than being handed a verdict the catalog cannot
    /// support. This is the arm that used to manufacture `completed`.
    #[test]
    fn a_closed_session_with_no_record_reports_unknown() {
        let (_root, project) = closed_session_with_record(None);
        let catalog = load_project_sessions(&project, 50).expect("catalog");
        assert_eq!(catalog.entries[0].status.as_deref(), Some("unknown"));
    }

    /// An open session is still open. The change touches only the closed arm.
    #[test]
    fn an_open_session_still_reports_open() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        let database = canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().expect("state dir")).expect("state dir");
        let store = open_canonical_store(&database).expect("store");
        block_on(store.create(CreateSession {
            id: Some("sess-open".to_string()),
            project_scope: Some(project.clone()),
            session_type: Some(SessionType::User),
            ..CreateSession::default()
        }))
        .expect("session");
        let catalog = load_project_sessions(&project, 50).expect("catalog");
        assert_eq!(catalog.entries[0].status.as_deref(), Some("open"));
    }

    #[test]
    fn a_family_past_the_cap_keeps_the_path_to_the_current_branch() {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        let database = canonical_session_store_path(&project);
        std::fs::create_dir_all(database.parent().expect("state dir")).expect("state dir");
        let store = open_canonical_store(&database).expect("store");
        let create = |id: String, parent: Option<String>| {
            block_on(store.create(CreateSession {
                id: Some(id),
                parent_session_id: parent,
                project_scope: Some(project.clone()),
                session_type: Some(SessionType::User),
                ..CreateSession::default()
            }))
            .expect("session");
        };
        create("root".into(), None);
        for fork in 0..MAX_SESSION_LIMIT + 50 {
            create(format!("fork-{fork:03}"), Some("root".into()));
        }
        let last = format!("fork-{:03}", MAX_SESSION_LIMIT + 49);
        create("current".into(), Some(last.clone()));

        let family = load_session_family(&project, "current").expect("family");
        assert_eq!(family.len(), MAX_SESSION_LIMIT);
        for kept in ["root", last.as_str(), "current"] {
            assert!(family.iter().any(|entry| entry.id == kept), "{kept}");
        }
    }
}
