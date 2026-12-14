//! `session_control_endpoint` — where a second process on this machine finds a
//! running session's control socket.
//!
//! The control socket itself already exists and already serves stop, steer and
//! status ([`crate::session_control_endpoint`]'s counterpart lives in
//! `burin_tui_headless::control_socket`). What was missing is any way to learn
//! its address: the path came only from an operator's `--control-socket`
//! argument and was written nowhere, so a running interactive session could not
//! be found at all.
//!
//! This record closes that, and nothing else. It publishes an address; it
//! defines no control, no transport and no semantics.
//!
//! ```json
//! {
//!   "schema": "burin.session_control_endpoint.v1",
//!   "sessionId": "...",
//!   "socketPath": "/tmp/burin-ctl-<pid>-<sequence>-<digest>.sock",
//!   "pid": 12345,
//!   "surface": "tui",
//!   "startedAt": 1700000000
//! }
//! ```
//!
//! **Why the socket is not beside this file.** A Unix socket address is a
//! fixed-size struct, so its path has a hard kernel ceiling that
//! `burin_tui_headless::control_socket::check_path` enforces at 103 bytes. A
//! per-session socket under `<project>/.burin/agents/` exceeds that on an
//! ordinary checkout as soon as a session id is appended, and it would fail at
//! bind rather than at review. So the socket gets a short digest-named path in
//! `/tmp` and this record, which has no length limit, carries the address.
//! That split is the workspace daemon's existing convention, where a project
//! state file names a socket in `/tmp` (`DaemonProtocol.swift`), not a new one.
//!
//! **Liveness is proven, not assumed.** A process can die without removing its
//! file, so a reader takes the same `kill(pid, 0)` probe the daemon takes
//! rather than treating the record's existence as proof. A stale record is
//! therefore never mistaken for a live session, which matters more here than
//! usual: the reader's next move is to connect and send a stop.

use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use crate::presence_lease::{agents_dir, ensure_agents_dir, pid_alive, sanitize};

/// Schema of the record this module writes and reads.
pub const SESSION_CONTROL_ENDPOINT_SCHEMA: &str = "burin.session_control_endpoint.v1";

/// Which surface published the endpoint. Same vocabulary as the presence lease.
pub const SURFACE_TUI: &str = "tui";

/// One running session's control address.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionControlEndpoint {
    pub schema: String,
    #[serde(rename = "sessionId")]
    pub session_id: String,
    #[serde(rename = "socketPath")]
    pub socket_path: PathBuf,
    pub pid: i32,
    pub surface: String,
    #[serde(rename = "startedAt")]
    pub started_at: u64,
}

impl SessionControlEndpoint {
    /// Whether the publishing process is still running.
    ///
    /// There is no heartbeat here, unlike the presence lease. This record is
    /// read at the moment someone wants to connect, and the connect attempt is
    /// itself the freshness check: the socket of a dead session refuses.
    pub fn is_live(&self) -> bool {
        pid_alive(self.pid)
    }
}

/// A short socket path for this process to bind.
///
/// Keyed on the process, not the session, because the socket has to be bound
/// before the session exists: a controller that connects during bring-up must
/// read `starting` rather than a connection refusal it cannot tell apart from
/// a finished run. The session id is not known that early.
///
/// The pid alone would not do. A dead predecessor's socket file outlives it,
/// and while the endpoint replaces a dead socket it refuses a live one, so a
/// recycled pid could refuse startup outright. Mixing in the start instant
/// removes that without a registry to consult.
///
/// Two calls in one process never share a path. The clock alone did not
/// promise that: macOS reports microseconds, so parallel tests calling this in
/// the same microsecond got one path and the second bind found the first's
/// socket (#9290). A per-process sequence number breaks the tie, and it goes
/// into the path verbatim: hashed together with the clock and cut to 32 bits,
/// two of 4,000 calls collided about once in a thousand runs (#9622). The
/// longest path, a 7-digit pid and a 20-digit sequence, is 57 bytes.
pub fn socket_path_for_process() -> PathBuf {
    static SEQUENCE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let pid = std::process::id();
    let sequence = SEQUENCE.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.subsec_nanos())
        .unwrap_or_default();
    let digest = Sha256::digest(format!("{pid}:{nanos}").as_bytes());
    let short: String = digest
        .iter()
        .take(4)
        .map(|byte| format!("{byte:02x}"))
        .collect();
    PathBuf::from(format!("/tmp/burin-ctl-{pid}-{sequence}-{short}.sock"))
}

/// Path of one session's endpoint record.
pub fn record_path(project_root: &Path, session_id: &str) -> PathBuf {
    agents_dir(project_root).join(format!("{}.control.json", sanitize(session_id)))
}

/// Removes the endpoint record when the publishing session ends.
///
/// Tied to a guard rather than to an explicit teardown call because the TUI has
/// several exit paths and a record left behind advertises a control socket
/// nobody is serving. The pid probe would catch that, but a reader should not
/// have to rely on the probe to learn that the obvious thing is false.
///
/// It does not cover every death. A signal-terminated process never unwinds, so
/// `Drop` does not run and both the record and the socket file outlive it; this
/// was measured, not assumed, by killing a real session. That case is exactly
/// what [`SessionControlEndpoint::is_live`] exists for, which is why the probe
/// is the guarantee here and the guard is only the tidy path.
#[derive(Debug)]
pub struct EndpointGuard {
    path: PathBuf,
}

impl EndpointGuard {
    /// The record this guard will remove. Exposed for tests and diagnostics.
    pub fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for EndpointGuard {
    fn drop(&mut self) {
        let _ = std::fs::remove_file(&self.path);
    }
}

/// Publish where this session's control socket can be reached.
///
/// Written owner-readable only and atomically, through the same durable-file
/// owner the presence lease uses, so a reader never sees a half-written record.
pub fn publish(
    project_root: &Path,
    session_id: &str,
    socket_path: &Path,
    surface: &str,
) -> std::io::Result<EndpointGuard> {
    ensure_agents_dir(project_root)?;
    let record = SessionControlEndpoint {
        schema: SESSION_CONTROL_ENDPOINT_SCHEMA.to_string(),
        session_id: session_id.to_string(),
        socket_path: socket_path.to_path_buf(),
        pid: std::process::id() as i32,
        surface: surface.to_string(),
        started_at: now_secs(),
    };
    let path = record_path(project_root, session_id);
    burin_tui_durable_file::replace_private_json(&path, &record).map_err(std::io::Error::from)?;
    Ok(EndpointGuard { path })
}

/// Read one session's endpoint, whether or not its process is still alive.
///
/// A record with the wrong schema is not an endpoint. Returning `None` rather
/// than guessing keeps a future version's record from being driven by this one.
pub fn read(project_root: &Path, session_id: &str) -> Option<SessionControlEndpoint> {
    let body = burin_tui_durable_file::read(record_path(project_root, session_id)).ok()?;
    let record: SessionControlEndpoint = serde_json::from_slice(&body).ok()?;
    (record.schema == SESSION_CONTROL_ENDPOINT_SCHEMA).then_some(record)
}

/// Every live session control endpoint in this checkout, oldest first.
///
/// Dead records are skipped rather than removed. Pruning is the publisher's
/// job through its guard, and a reader that deletes another process's file
/// races the publisher that is about to rewrite it.
pub fn live_endpoints(project_root: &Path) -> Vec<SessionControlEndpoint> {
    let Ok(entries) = std::fs::read_dir(agents_dir(project_root)) else {
        return Vec::new();
    };
    let mut found: Vec<SessionControlEndpoint> = entries
        .flatten()
        .filter_map(|entry| {
            let name = entry.file_name();
            let name = name.to_str()?;
            if !name.ends_with(".control.json") {
                return None;
            }
            let body = burin_tui_durable_file::read(entry.path()).ok()?;
            let record: SessionControlEndpoint = serde_json::from_slice(&body).ok()?;
            (record.schema == SESSION_CONTROL_ENDPOINT_SCHEMA && record.is_live()).then_some(record)
        })
        .collect();
    found.sort_by_key(|record| (record.started_at, record.session_id.clone()));
    found
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|elapsed| elapsed.as_secs())
        .unwrap_or_default()
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    #[test]
    fn the_socket_path_is_short_regardless_of_the_project_or_session() {
        // The reason the socket is not beside the record. This asserts the
        // shape only: the authoritative ceiling check is the endpoint's own
        // `check_path`, which lives in a crate this one cannot depend on
        // without a cycle, so the binding site owns that assertion.
        let path = socket_path_for_process();
        assert!(path.as_os_str().len() < 64, "{}", path.display());
        assert!(path.starts_with("/tmp"));
        // Not under the temp directory, whose length the user and CI control:
        // macOS TMPDIR spends about half the ceiling, and a self-hosted
        // runner's `_work/_temp` spent all of it (#9290). Every test that
        // binds a socket takes its path from here for that reason.
        let temp = std::env::temp_dir();
        assert!(
            temp == Path::new("/tmp") || temp == Path::new("/tmp/") || !path.starts_with(&temp),
            "{} depends on TMPDIR {}",
            path.display(),
            temp.display()
        );
    }

    #[test]
    fn two_calls_in_one_process_never_share_a_socket_path() {
        // Parallel callers, as parallel tests are: the clock collided here.
        let start = std::sync::Arc::new(std::sync::Barrier::new(8));
        let threads: Vec<_> = (0..8)
            .map(|_| {
                let start = start.clone();
                std::thread::spawn(move || {
                    start.wait();
                    (0..500)
                        .map(|_| socket_path_for_process())
                        .collect::<Vec<_>>()
                })
            })
            .collect();
        let paths: std::collections::HashSet<PathBuf> = threads
            .into_iter()
            .flat_map(|thread| thread.join().expect("caller"))
            .collect();
        assert_eq!(paths.len(), 8 * 500);
    }

    #[test]
    fn a_published_endpoint_reads_back_and_is_live() {
        let project = TempDir::new().expect("tempdir");
        let socket = socket_path_for_process();
        let _guard = publish(project.path(), "s-1", &socket, SURFACE_TUI).expect("publish");

        let record = read(project.path(), "s-1").expect("endpoint reads back");
        assert_eq!(record.session_id, "s-1");
        assert_eq!(record.socket_path, socket);
        assert_eq!(record.surface, SURFACE_TUI);
        assert_eq!(record.pid, std::process::id() as i32);
        // The positive control: this process is alive, so a live probe that
        // can never say yes would fail here rather than passing by refusing
        // everything.
        assert!(record.is_live());
        assert_eq!(live_endpoints(project.path()).len(), 1);
    }

    #[test]
    fn a_record_is_owner_readable_only() {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let project = TempDir::new().expect("tempdir");
            let socket = socket_path_for_process();
            let guard = publish(project.path(), "s-2", &socket, SURFACE_TUI).expect("publish");
            let mode = std::fs::metadata(guard.path())
                .expect("metadata")
                .permissions()
                .mode()
                & 0o777;
            assert_eq!(mode, 0o600);
        }
    }

    #[test]
    fn dropping_the_guard_withdraws_the_address() {
        let project = TempDir::new().expect("tempdir");
        let socket = socket_path_for_process();
        let guard = publish(project.path(), "s-3", &socket, SURFACE_TUI).expect("publish");
        let path = guard.path().to_path_buf();
        assert!(path.exists());
        drop(guard);
        assert!(!path.exists());
        assert!(read(project.path(), "s-3").is_none());
        assert!(live_endpoints(project.path()).is_empty());
    }

    #[test]
    fn a_dead_publisher_is_not_a_live_endpoint() {
        // The negative control for the liveness probe. pid 1 is alive but is
        // not us, so the record has to be rejected on something other than
        // existence; an unreachable pid proves the probe answers no.
        let project = TempDir::new().expect("tempdir");
        let socket = socket_path_for_process();
        let guard = publish(project.path(), "s-4", &socket, SURFACE_TUI).expect("publish");
        let mut record = read(project.path(), "s-4").expect("endpoint reads back");
        record.pid = i32::MAX;
        burin_tui_durable_file::replace_private_json(guard.path(), &record).expect("rewrite");

        assert!(!record.is_live());
        assert!(live_endpoints(project.path()).is_empty());
        // The record is still there: a reader skips it, it does not delete it.
        assert!(read(project.path(), "s-4").is_some());
    }

    #[test]
    fn a_foreign_schema_is_not_an_endpoint() {
        let project = TempDir::new().expect("tempdir");
        let socket = socket_path_for_process();
        let guard = publish(project.path(), "s-5", &socket, SURFACE_TUI).expect("publish");
        let mut record = read(project.path(), "s-5").expect("endpoint reads back");
        record.schema = "burin.session_control_endpoint.v2".to_string();
        burin_tui_durable_file::replace_private_json(guard.path(), &record).expect("rewrite");

        assert!(read(project.path(), "s-5").is_none());
        assert!(live_endpoints(project.path()).is_empty());
    }
}
