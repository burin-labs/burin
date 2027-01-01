//! `presence_lease` — a per-checkout live-presence primitive so two agents
//! sharing ONE working copy never silently clobber each other.
//!
//! Phase-1 of concurrent-agent coordination. Each running agent (TUI, headless,
//! or IDE) writes a one-file-per-agent lease under
//! `<project_root>/.burin/agents/<session_id>.presence.json`:
//!
//! ```json
//! {
//!   "sessionId": "...",
//!   "pid": 12345,
//!   "host": "mymac.local",
//!   "surface": "headless",          // "ide" | "tui" | "headless"
//!   "startedAt": 1700000000,
//!   "heartbeatAt": 1700000123,
//!   "hotPaths": ["src/foo/**"]       // globs the agent intends to mutate
//! }
//! ```
//!
//! A DIRECTORY of one-file-per-agent avoids multi-writer contention on a single
//! shared document: every agent only ever writes its OWN file (atomically), and
//! reads the others'.
//!
//! Liveness mirrors the daemon's `kill(pid, 0) == 0` check (see
//! `Sources/BurinCore/Daemon/DaemonProtocol.swift`) AND a heartbeat freshness
//! window (`now - heartbeatAt < STALE_AFTER_SECS`): a process can die without
//! removing its file, and a stuck process keeps its pid alive without making
//! progress, so we require BOTH signals. Dead/stale leases are pruned
//! opportunistically under an advisory directory lock (mirrors the
//! `credentials.rs` `File::lock()` precedent) so two scanners don't race the
//! prune.
//!
//! The decision policy is safety-biased — isolate > interrupt > clobber:
//!   * no live peer                         => `proceed` (write my lease)
//!   * live peer, no hot-path overlap       => `proceed` (write my lease)
//!   * live peer WITH hot-path overlap      => `take_worktree` (auto-pivot)
//!   * a peer whose liveness can't be read  => treat as overlap (`take_worktree`)
//!   * worktree pivot itself fails          => `request_permission` (escalate)
//!
//! Intent handshake: on overlap, the Harn gate first ASKS the overlapping peer
//! (via the sibling `project.peer_message` mailbox) whether it still needs the
//! contended paths — see `lib/runtime/peer-messaging.harn` and
//! `docs/design/agent-coordination-protocol.md`. When the peer answers `release`,
//! the gate re-claims with `force: true` so we proceed in place instead of
//! pivoting; `keep`/timeout falls through to the conservative pivot below.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use crate::peer_message::string_list;
use burin_tui_util::burin_dir::linked_folder;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// Heartbeats older than this (seconds) mark a lease stale even if the pid is
/// still alive. Mirrors the daemon's ~30s liveness window.
pub const STALE_AFTER_SECS: u64 = 30;

/// The lease directory, relative to the project root. Lives under the gitignored
/// `.burin/` substrate so leases never get committed.
const AGENTS_DIR: &str = ".burin/agents";

/// One agent's on-disk presence lease.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PresenceLease {
    #[serde(rename = "sessionId")]
    pub session_id: String,
    pub pid: i32,
    pub host: String,
    /// "ide" | "tui" | "headless".
    pub surface: String,
    #[serde(rename = "startedAt")]
    pub started_at: u64,
    #[serde(rename = "heartbeatAt")]
    pub heartbeat_at: u64,
    /// Globs the agent intends to mutate.
    #[serde(rename = "hotPaths", default)]
    pub hot_paths: Vec<String>,
}

/// Seconds since the Unix epoch (saturating; never panics).
fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Best-effort host name (the value never gates a decision; it is forensic).
fn host_name() -> String {
    std::env::var("HOSTNAME")
        .ok()
        .filter(|h| !h.is_empty())
        .unwrap_or_else(|| "unknown".to_string())
}

/// The current process id, cross-platform.
fn current_pid() -> i32 {
    std::process::id() as i32
}

/// Whether `pid` is alive. `kill(pid, 0)` returns 0 when the process exists
/// (mirrors `DaemonProtocol.isRunning`). On non-Unix we cannot probe cheaply,
/// so we fall back to the heartbeat window alone (return `true` here and let the
/// freshness check decide).
#[cfg(unix)]
pub(crate) fn pid_alive(pid: i32) -> bool {
    // SAFETY: `kill` with signal 0 performs only the existence/permission check
    // and delivers no signal. A non-zero pid is required; pid 0 would signal the
    // whole process group, so treat it as not-alive.
    if pid <= 0 {
        return false;
    }
    // POSIX: rc==0 means the process exists and we may signal it. rc==-1 with
    // EPERM means it exists but we lack permission — still alive. ESRCH (and
    // any other errno) means not alive.
    let rc = unsafe { libc_kill(pid, 0) };
    if rc == 0 {
        return true;
    }
    std::io::Error::last_os_error().kind() == std::io::ErrorKind::PermissionDenied
}

#[cfg(not(unix))]
pub(crate) fn pid_alive(_pid: i32) -> bool {
    // No cheap probe; the heartbeat-freshness check is the liveness signal.
    true
}

#[cfg(unix)]
extern "C" {
    #[link_name = "kill"]
    fn libc_kill(pid: i32, sig: i32) -> i32;
}

impl PresenceLease {
    /// Whether this lease represents a live agent: the pid is alive AND the
    /// heartbeat is fresh. A process can die without unlinking its file, and a
    /// stuck process keeps its pid alive without heartbeating — so we require
    /// BOTH.
    pub fn is_live(&self, now: u64) -> bool {
        let fresh = now.saturating_sub(self.heartbeat_at) < STALE_AFTER_SECS;
        fresh && pid_alive(self.pid)
    }
}

/// Absolute path to the agents lease directory for `project_root`. Shared with
/// the sibling `peer_message` capability, whose mailboxes live alongside the
/// leases in the same `.burin/agents/` substrate.
pub(crate) fn agents_dir(project_root: &Path) -> PathBuf {
    project_root.join(AGENTS_DIR)
}

/// Create the agents directory, routing through the one owner of the
/// project-local `.burin/` self-ignoring invariant so leases and inboxes never
/// show up in the user's `git status`.
pub(crate) fn ensure_agents_dir(project_root: &Path) -> std::io::Result<PathBuf> {
    burin_tui_util::burin_dir::ensure_project_burin_subdir(project_root, "agents")
}

/// Path to one session's lease file. The session id is sanitized so it is a
/// safe single filename component (no path traversal, no separators).
fn lease_path(project_root: &Path, session_id: &str) -> PathBuf {
    agents_dir(project_root).join(format!("{}.presence.json", sanitize(session_id)))
}

/// Reduce an arbitrary session id to a filename-safe token. Keeps alphanumerics,
/// `-`, `_`, and `.`; everything else becomes `_`. Empty input becomes `session`.
/// Shared with the sibling `peer_message` capability so both derive identical
/// per-session filenames (no path traversal) from a SessionFoundation id.
pub(crate) fn sanitize(session_id: &str) -> String {
    let cleaned: String = session_id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || c == '-' || c == '_' || c == '.' {
                c
            } else {
                '_'
            }
        })
        .collect();
    let trimmed = cleaned.trim_matches('.').to_string();
    if trimmed.is_empty() {
        "session".to_string()
    } else {
        trimmed
    }
}

/// Read and parse one lease file, or `None` when absent/corrupt. Best-effort: a
/// corrupt file is treated as absent rather than failing the scan.
fn read_lease(path: &Path) -> Option<PresenceLease> {
    let bytes = burin_tui_durable_file::read(path).ok()?;
    serde_json::from_slice::<PresenceLease>(&bytes).ok()
}

/// Read one session's lease directly. Used by the peer-message transport to
/// discover whether an addressed peer published a cloud task-message backend.
pub(crate) fn read_session_lease(project_root: &Path, session_id: &str) -> Option<PresenceLease> {
    if session_id.is_empty() {
        return None;
    }
    read_lease(&lease_path(project_root, session_id))
}

/// Write `lease` to its file, so a reader scanning the agents directory never
/// picks up a half-written lease.
fn write_lease(project_root: &Path, lease: &PresenceLease) -> std::io::Result<()> {
    ensure_agents_dir(project_root)?;
    let path = lease_path(project_root, &lease.session_id);
    burin_tui_durable_file::replace_json(&path, lease).map_err(std::io::Error::from)
}

/// Acquire a best-effort exclusive advisory lock on ONE session's lease, held for
/// the duration of a read-modify-write.
///
/// A lease is not single-writer any more. The claim/heartbeat dispatch path and
/// the background presence keeper (bc#6497) both read-modify-write the same file,
/// and without mutual exclusion two interleaved cycles lose an update — a
/// keeper's plain heartbeat refresh silently drops the hot paths a concurrent
/// claim had just published, because it wrote back a copy it had read before
/// they existed.
///
/// Best-effort like the prune lock: a lock failure degrades to the unlocked
/// read-modify-write rather than failing the operation.
fn acquire_lease_lock(project_root: &Path, session_id: &str) -> Option<std::fs::File> {
    let dir = ensure_agents_dir(project_root).ok()?;
    let path = dir.join(format!("{}.presence.lock", sanitize(session_id)));
    let file = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&path)
        .ok()?;
    file.lock().ok()?;
    Some(file)
}

/// Acquire a best-effort advisory lock on the agents dir for the prune step, so
/// two concurrent scanners don't both try to unlink the same dead lease. Mirrors
/// the `credentials.rs` `File::lock()` precedent. Returns the locked handle;
/// the OS lock releases on drop. A lock failure is non-fatal (we just skip the
/// exclusive guarantee and prune best-effort).
fn acquire_prune_lock(project_root: &Path) -> Option<std::fs::File> {
    let dir = ensure_agents_dir(project_root).ok()?;
    let path = dir.join(".prune.lock");
    let file = std::fs::OpenOptions::new()
        .create(true)
        .read(true)
        .write(true)
        .truncate(false)
        .open(&path)
        .ok()?;
    file.lock().ok()?;
    Some(file)
}

/// Scan every lease in the directory. Prunes dead/stale leases (other than
/// `keep_session`, which is the caller's own about-to-be-written lease) under an
/// advisory lock, and returns the LIVE peers (excluding `keep_session`).
fn scan_live_peers(project_root: &Path, keep_session: &str) -> Vec<PresenceLease> {
    // Files behind a link are not this project's leases, and pruning deletes.
    if linked_folder(project_root, "agents").is_some() {
        return Vec::new();
    }
    let dir = agents_dir(project_root);
    let now = now_secs();
    let keep = sanitize(keep_session);

    // Take the prune lock so a concurrent scanner doesn't double-unlink.
    let _guard = acquire_prune_lock(project_root);

    let mut live: Vec<PresenceLease> = Vec::new();
    let entries = match std::fs::read_dir(&dir) {
        Ok(entries) => entries,
        // No directory yet => no peers. This is the single-agent fast path: one
        // empty-dir scan and we're done.
        Err(_) => return live,
    };

    for entry in entries.flatten() {
        let path = entry.path();
        let name = match path.file_name().and_then(|n| n.to_str()) {
            Some(n) => n,
            None => continue,
        };
        if !name.ends_with(".presence.json") {
            continue;
        }
        match read_lease(&path) {
            Some(lease) => {
                let is_self = sanitize(&lease.session_id) == keep;
                if lease.is_live(now) {
                    if !is_self {
                        live.push(lease);
                    }
                } else if !is_self {
                    // Dead or stale, and not our own file => prune it.
                    let _ = std::fs::remove_file(&path);
                }
            }
            // Unreadable => prune ONLY once it is older than the staleness
            // window. A lease that will not parse right now is not evidence
            // that its agent died: it is far more often evidence of a
            // concurrent writer, and deleting it is silent, permanent data
            // loss for a live agent whose refresher only rewrites a file that
            // still exists. Our own `write_lease` replaces atomically for
            // exactly this reason, but the directory is a shared on-disk
            // contract that test fixtures, other tools, and an editor can all
            // write, and one truncate window then unlinks a live peer. The
            // symptom is the worst kind: the gate reports `peer_count: 0` and
            // proceeds, so a coordination failure reads as "no peers here".
            //
            // Waiting out the staleness window keeps the original intent —
            // genuinely corrupt files still go — while making the mid-write
            // case impossible to lose, because no writer holds a file
            // truncated for thirty seconds.
            None if unreadable_lease_is_stale(&path, now) => {
                let _ = std::fs::remove_file(&path);
            }
            // Unreadable and recent: skip it. Not live (we cannot read its hot
            // paths, so claiming an overlap would be invention) and not
            // deleted.
            None => {}
        }
    }
    live
}

/// Whether an unreadable lease file has sat unreadable long enough to be
/// corrupt rather than mid-write.
///
/// Keyed on the file's own modification time against the same
/// [`STALE_AFTER_SECS`] window a readable lease is held to, so "too old to be a
/// live agent" means one thing in this module. A file whose mtime cannot be
/// read is left alone: an unreadable file with an unreadable timestamp is the
/// case with the least evidence, and the safe direction there is to keep it.
fn unreadable_lease_is_stale(path: &Path, now: u64) -> bool {
    let Ok(modified) = std::fs::metadata(path).and_then(|meta| meta.modified()) else {
        return false;
    };
    let Ok(age) = modified.duration_since(std::time::UNIX_EPOCH) else {
        return false;
    };
    now.saturating_sub(age.as_secs()) >= STALE_AFTER_SECS
}

/// Whether `a` and `b` (path globs) could touch overlapping files. Conservative:
/// when either pattern is a prefix/glob ancestor of the other we report overlap.
/// We only support the small glob vocabulary the start-gate seeds (`*`, `**`,
/// and literal path segments), so we avoid pulling a glob crate into this
/// deliberately-light host crate.
pub fn globs_overlap(a: &str, b: &str) -> bool {
    let na = normalize_glob(a);
    let nb = normalize_glob(b);
    if na.is_empty() || nb.is_empty() {
        return false;
    }
    glob_matches_prefix(&na, &nb) || glob_matches_prefix(&nb, &na)
}

/// Normalize a glob: trim, drop a leading `./`, collapse a trailing `/`.
fn normalize_glob(g: &str) -> String {
    let mut s = g.trim().to_string();
    if let Some(rest) = s.strip_prefix("./") {
        s = rest.to_string();
    }
    while s.ends_with('/') {
        s.pop();
    }
    s
}

/// Whether glob `pat` could match a path that also lies under `other` (or vice
/// versa), by walking path segments. `**` matches any number of segments; `*`
/// matches a single segment's worth of characters; a literal segment must match.
/// A pattern that runs out of segments while the other still has more is treated
/// as a directory prefix (overlap), since the start-gate's globs are
/// directory-rooted intents like `src/foo/**` vs `src/foo/bar.rs`.
fn glob_matches_prefix(pat: &str, other: &str) -> bool {
    let p: Vec<&str> = pat.split('/').collect();
    let o: Vec<&str> = other.split('/').collect();
    seg_overlap(&p, &o)
}

fn seg_overlap(p: &[&str], o: &[&str]) -> bool {
    match (p.first(), o.first()) {
        // Both exhausted => fully co-located.
        (None, None) => true,
        // One side exhausted => the other is a deeper path under it => overlap
        // (directory-prefix semantics).
        (None, Some(_)) | (Some(_), None) => true,
        (Some(&ps), Some(&os)) => {
            if ps == "**" {
                // `**` can consume zero-or-more segments on the pattern side.
                seg_overlap(&p[1..], o) || (!o.is_empty() && seg_overlap(p, &o[1..]))
            } else if os == "**" {
                seg_overlap(p, &o[1..]) || (!p.is_empty() && seg_overlap(&p[1..], o))
            } else if seg_token_overlap(ps, os) {
                seg_overlap(&p[1..], &o[1..])
            } else {
                false
            }
        }
    }
}

/// Whether two single path segments can refer to the same name. `*` wildcards a
/// run of characters within one segment; otherwise a literal match is required.
fn seg_token_overlap(a: &str, b: &str) -> bool {
    if a == "*" || b == "*" {
        return true;
    }
    if a.contains('*') || b.contains('*') {
        // Cheap star-glob: anchor on the literal prefix before the first `*`.
        return star_segment_overlap(a, b);
    }
    a == b
}

/// Overlap test for single segments that may contain `*` wildcards. We treat `*`
/// as "any chars" and check that the non-wildcard literal pieces are compatible
/// at the shared prefix. This is intentionally permissive (we'd rather pivot to
/// a worktree on a near-miss than risk a clobber).
fn star_segment_overlap(a: &str, b: &str) -> bool {
    let a_prefix: String = a.chars().take_while(|c| *c != '*').collect();
    let b_prefix: String = b.chars().take_while(|c| *c != '*').collect();
    a_prefix.starts_with(&b_prefix) || b_prefix.starts_with(&a_prefix)
}

/// The decision the gate should act on.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    /// No live peer or no overlap — safe to proceed in this checkout.
    Proceed,
    /// A live peer claims overlapping hot paths — pivot to an isolated worktree.
    TakeWorktree,
    /// Pivot was needed but could not be performed — escalate to the user.
    RequestPermission,
}

impl Verdict {
    /// The wire spelling. This enum is the ONE owner of these strings: the gate
    /// serializes them into the receipt here, and every consumer reads them back
    /// through [`Verdict::from_wire`] rather than comparing a literal of its own.
    pub fn as_str(self) -> &'static str {
        match self {
            Verdict::Proceed => "proceed",
            Verdict::TakeWorktree => "take_worktree",
            Verdict::RequestPermission => "request_permission",
        }
    }

    /// Read a verdict back off a receipt.
    ///
    /// Unknown spellings are `None`, not a defaulted `Proceed`: a consumer that
    /// cannot understand the verdict must not silently act as though the gate
    /// cleared it. The headless relocation path treats `None` as "not
    /// actionable" and runs in place, which is the safe direction.
    pub fn from_wire(value: &str) -> Option<Self> {
        match value {
            "proceed" => Some(Verdict::Proceed),
            "take_worktree" => Some(Verdict::TakeWorktree),
            "request_permission" => Some(Verdict::RequestPermission),
            _ => None,
        }
    }
}

/// Pure policy: given the live peers and my intended hot paths, decide. No I/O,
/// so it is trivially unit-testable and is the mechanism-fitness core.
pub fn decide(peers: &[PresenceLease], my_hot_paths: &[String]) -> Verdict {
    if peers.is_empty() {
        return Verdict::Proceed;
    }
    // Any overlap with any live peer => isolate.
    for peer in peers {
        if peer_overlaps(peer, my_hot_paths) {
            return Verdict::TakeWorktree;
        }
    }
    // Live peers, but none overlap our declared intent => proceed.
    Verdict::Proceed
}

/// Whether a peer's declared hot paths overlap mine. A peer that declared NO hot
/// paths is treated as "intends to touch anything" (conservative): we can't rule
/// out a clobber, so it overlaps. Likewise, if I declared no hot paths, I might
/// touch anything, so any live peer overlaps.
fn peer_overlaps(peer: &PresenceLease, my_hot_paths: &[String]) -> bool {
    if peer.hot_paths.is_empty() || my_hot_paths.is_empty() {
        return true;
    }
    for mine in my_hot_paths {
        for theirs in &peer.hot_paths {
            if globs_overlap(mine, theirs) {
                return true;
            }
        }
    }
    false
}

/// Create a sibling git worktree to isolate this agent from an overlapping peer.
/// Returns the new worktree path on success. Mirrors the Swift
/// `GitService.createWorktree` shell-out (`git worktree add -b <branch> <path>`),
/// through the shared credential-withholding child boundary.
fn create_sibling_worktree(project_root: &Path, session_id: &str) -> std::io::Result<PathBuf> {
    let token = sanitize(session_id);
    let branch = format!("peer-coord/{token}");
    // Place the worktree as a sibling of the checkout so it shares the parent
    // directory but is a distinct working copy.
    let parent = project_root.parent().unwrap_or(project_root);
    let dir_name = format!(
        "{}-peer-{}",
        project_root
            .file_name()
            .and_then(|n| n.to_str())
            .unwrap_or("checkout"),
        token
    );
    let target = parent.join(dir_name);
    if target.exists() {
        // Idempotent: a previous claim already pivoted this session. Still ask
        // for the trust grant — a tree created before bc#6598 shipped has no
        // ledger entry, and the grant refuses if one already exists.
        derive_worktree_trust(project_root, &target);
        return Ok(target);
    }

    let output = burin_tui_util::project_git::project_git_change(project_root)
        .map_err(std::io::Error::other)?
        .arg("worktree")
        .arg("add")
        .arg("-b")
        .arg(&branch)
        .arg(&target)
        .output()?;
    if output.status.success() {
        derive_worktree_trust(project_root, &target);
        Ok(target)
    } else {
        Err(std::io::Error::other(format!(
            "git worktree add failed: {}",
            String::from_utf8_lossy(&output.stderr).trim()
        )))
    }
}

/// Ask the permissions lane to trust the worktree we just made (bc#6598).
///
/// A worktree is a different path, so the checkout's trust entry cannot cover
/// it, and the directory did not exist for the user to trust in advance. Left
/// alone, the pivot relocates the agent into a tree where every write, command,
/// and network call is denied — the isolation works and the work becomes
/// impossible.
///
/// Whether the grant is allowed is not decided here. This says what happened
/// (Burin made this directory, from that one, doing this); `permission_policy`
/// decides, and refuses when the parent is not itself trusted or when the path
/// already carries a decision the user made.
///
/// A refusal is not a failure of the pivot, so it does not fail the pivot. The
/// worktree is real and the isolation is correct either way; the agent will
/// simply hit the ordinary untrusted-workspace denial, which already explains
/// itself and already tells the user how to fix it.
fn derive_worktree_trust(project_root: &Path, worktree: &Path) {
    let _ = burin_tui_permissions::grant_derived_workspace_trust(
        &worktree.to_string_lossy(),
        &project_root.to_string_lossy(),
        "peer_coordination_isolation_worktree",
    );
}

/// Build the lease for this process from caller-supplied intent.
fn my_lease(
    session_id: &str,
    surface: &str,
    hot_paths: Vec<String>,
    started_at: u64,
) -> PresenceLease {
    let now = now_secs();
    PresenceLease {
        session_id: session_id.to_string(),
        pid: current_pid(),
        host: host_name(),
        surface: surface.to_string(),
        started_at: if started_at == 0 { now } else { started_at },
        heartbeat_at: now,
        hot_paths,
    }
}

// ---------------------------------------------------------------------------
// Host-capability entry points (`project.peer_presence`), dispatched on `op`.
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum PresenceOperation {
    Peers,
    Claim,
    Heartbeat,
    Release,
}

impl PresenceOperation {
    fn parse(value: Option<&Value>) -> Result<Self, String> {
        match value {
            None => Ok(Self::Peers),
            Some(Value::String(operation)) if operation == "peers" => Ok(Self::Peers),
            Some(Value::String(operation)) if operation == "claim" => Ok(Self::Claim),
            Some(Value::String(operation)) if operation == "heartbeat" => Ok(Self::Heartbeat),
            Some(Value::String(operation)) if operation == "release" => Ok(Self::Release),
            Some(Value::String(operation)) => {
                Err(format!("unknown peer presence operation: {operation}"))
            }
            Some(_) => Err("project.peer_presence op must be a string".to_string()),
        }
    }
}

fn validated_session_id(args: &Value) -> Result<&str, String> {
    args.get("session_id")
        .and_then(Value::as_str)
        .filter(|session_id| !session_id.trim().is_empty())
        .ok_or_else(|| "project.peer_presence requires a non-empty session_id".to_string())
}

/// Read live peers without writing a lease (`op: "peers"`). Read-only side of
/// the capability; still prunes dead leases opportunistically.
pub fn peers(project_root: &Path, args: &Value) -> Value {
    let session_id = args.get("session_id").and_then(Value::as_str).unwrap_or("");
    let live = scan_live_peers(project_root, session_id);
    json!({ "peers": peers_to_json(&live) })
}

/// Scan peers, decide, write/refresh my lease, and auto-pivot to a worktree on
/// overlap (`op: "claim"`). Returns the verdict the Harn start-gate acts on.
pub fn claim(project_root: &Path, args: &Value) -> Value {
    let session_id = args
        .get("session_id")
        .and_then(Value::as_str)
        .unwrap_or("")
        .to_string();
    let surface = args
        .get("surface")
        .and_then(Value::as_str)
        .unwrap_or("headless")
        .to_string();
    let hot_paths = string_list(args.get("hot_paths"));
    let started_at = args.get("started_at").and_then(Value::as_u64).unwrap_or(0);
    // `force` proceeds (writes my lease) even on overlap. The Harn intent
    // handshake sets this AFTER an overlapping peer has explicitly answered
    // `release` — the peer told us it no longer needs the contended paths, so a
    // re-derived `take_worktree` here would be a spurious pivot that defeats the
    // handshake. Default false preserves the conservative blind-pivot policy.
    let force_proceed = args.get("force").and_then(Value::as_bool).unwrap_or(false);

    let live = scan_live_peers(project_root, &session_id);
    let verdict = if force_proceed {
        Verdict::Proceed
    } else {
        decide(&live, &hot_paths)
    };

    match verdict {
        Verdict::Proceed => {
            // Safe to stay in this checkout: publish my lease so the NEXT agent
            // sees me.
            let lease = my_lease(&session_id, &surface, hot_paths, started_at);
            // Same lock as the heartbeat path: the keeper may already be
            // refreshing this lease, and a re-claim must not race it.
            let _lock = acquire_lease_lock(project_root, &session_id);
            let _ = write_lease(project_root, &lease);
            json!({
                "verdict": Verdict::Proceed.as_str(),
                "peers": peers_to_json(&live),
                "lease_path": lease_path(project_root, &session_id).to_string_lossy(),
            })
        }
        Verdict::TakeWorktree => match create_sibling_worktree(project_root, &session_id) {
            Ok(worktree) => {
                // Re-home my lease into the new worktree's `.burin/agents/` so a
                // third agent landing in EITHER checkout sees an accurate map,
                // and clear my hot paths in the original checkout.
                let lease = my_lease(&session_id, &surface, hot_paths, started_at);
                let _ = write_lease(&worktree, &lease);
                json!({
                    "verdict": Verdict::TakeWorktree.as_str(),
                    "peers": peers_to_json(&live),
                    "worktree_path": worktree.to_string_lossy(),
                    "lease_path": lease_path(&worktree, &session_id).to_string_lossy(),
                })
            }
            Err(error) => {
                // Could not isolate => escalate rather than risk a clobber.
                json!({
                    "verdict": Verdict::RequestPermission.as_str(),
                    "peers": peers_to_json(&live),
                    "error": error.to_string(),
                })
            }
        },
        Verdict::RequestPermission => json!({
            "verdict": Verdict::RequestPermission.as_str(),
            "peers": peers_to_json(&live),
        }),
    }
}

/// Refresh my lease's heartbeat (`op: "heartbeat"`). Called on the agent loop's
/// turn boundary. A no-op if my lease was never written.
pub fn heartbeat(project_root: &Path, args: &Value) -> Value {
    let session_id = args.get("session_id").and_then(Value::as_str).unwrap_or("");
    if session_id.is_empty() {
        return json!({ "refreshed": false });
    }
    // Hold the lease lock across the whole read-modify-write: the background
    // presence keeper refreshes the same file, and an interleaved cycle would
    // write back a copy read before the caller's new fields existed.
    let _lock = acquire_lease_lock(project_root, session_id);
    let path = lease_path(project_root, session_id);
    let Some(mut lease) = read_lease(&path) else {
        return json!({ "refreshed": false });
    };
    lease.heartbeat_at = now_secs();
    let refreshed = write_lease(project_root, &lease).is_ok();
    json!({ "refreshed": refreshed })
}

/// Remove my lease (`op: "release"`) on clean shutdown.
pub fn release(project_root: &Path, args: &Value) -> Value {
    let session_id = args.get("session_id").and_then(Value::as_str).unwrap_or("");
    if session_id.is_empty() {
        return json!({ "released": false });
    }
    let removed = linked_folder(project_root, "agents").is_none()
        && std::fs::remove_file(lease_path(project_root, session_id)).is_ok();
    json!({ "released": removed })
}

/// Validate and dispatch one `project.peer_presence` call.
pub fn dispatch(project_root: &Path, args: &Value) -> Result<Value, String> {
    let operation = PresenceOperation::parse(args.get("op"))?;
    validated_session_id(args)?;
    if !args.is_object() {
        return Err("project.peer_presence requires an object argument".to_string());
    }

    Ok(match operation {
        PresenceOperation::Peers => peers(project_root, args),
        PresenceOperation::Claim => claim(project_root, args),
        PresenceOperation::Heartbeat => heartbeat(project_root, args),
        PresenceOperation::Release => release(project_root, args),
    })
}

fn peers_to_json(peers: &[PresenceLease]) -> Value {
    Value::Array(
        peers
            .iter()
            .map(|p| serde_json::to_value(p).unwrap_or(Value::Null))
            .collect(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use tempfile::TempDir;

    fn lease(session: &str, pid: i32, heartbeat: u64, hot: &[&str]) -> PresenceLease {
        PresenceLease {
            session_id: session.to_string(),
            pid,
            host: "test".to_string(),
            surface: "headless".to_string(),
            started_at: heartbeat,
            heartbeat_at: heartbeat,
            hot_paths: hot.iter().map(|s| s.to_string()).collect(),
        }
    }

    /// A live peer must survive a scan that catches its lease mid-write.
    ///
    /// This is the whole defect: a refresher that truncates before writing
    /// leaves a zero-length window, the scan could not parse it, and the file
    /// was unlinked — so a live agent vanished and the gate reported no peers
    /// at all. The falsifier is the surviving file plus the live peer beside
    /// it; before the fix the file is gone and this reads zero.
    #[test]
    fn a_lease_caught_mid_write_is_not_unlinked() {
        let dir = TempDir::new().expect("tempdir");
        let root = dir.path();
        ensure_agents_dir(root).expect("agents dir");

        // A readable live peer, so the scan is proven to be looking here at all
        // and a zero result cannot come from an empty directory.
        write_lease(
            root,
            &lease("live-peer", current_pid(), now_secs(), &["src/a"]),
        )
        .expect("write live peer");

        // The mid-write window: the file exists and is empty.
        let torn = agents_dir(root).join("mid-write.presence.json");
        std::fs::write(&torn, b"").expect("write torn lease");

        let peers = scan_live_peers(root, "self");
        assert!(
            torn.exists(),
            "a lease that is merely unreadable right now must not be unlinked"
        );
        assert_eq!(
            peers
                .iter()
                .map(|p| p.session_id.as_str())
                .collect::<Vec<_>>(),
            vec!["live-peer"],
            "an unreadable lease is not a live peer either"
        );
    }

    /// A genuinely corrupt lease still goes, so the fix does not turn the
    /// prune off. Its mtime is pushed past the staleness window, which is the
    /// one thing that separates corrupt from mid-write.
    #[test]
    fn a_lease_unreadable_past_the_stale_window_is_still_pruned() {
        let dir = TempDir::new().expect("tempdir");
        let root = dir.path();
        ensure_agents_dir(root).expect("agents dir");

        let corrupt = agents_dir(root).join("corrupt.presence.json");
        let handle = std::fs::File::create(&corrupt).expect("create corrupt lease");
        std::io::Write::write_all(&mut &handle, b"{ not json").expect("write corrupt lease");
        let old = std::time::SystemTime::UNIX_EPOCH
            + std::time::Duration::from_secs(now_secs() - STALE_AFTER_SECS - 60);
        handle.set_modified(old).expect("age the corrupt lease");
        drop(handle);

        let peers = scan_live_peers(root, "self");
        assert!(peers.is_empty());
        assert!(
            !corrupt.exists(),
            "a lease that has been unreadable past the stale window is corrupt, not mid-write"
        );
    }

    #[cfg(unix)]
    #[test]
    fn nothing_is_pruned_or_released_behind_a_link() {
        let dir = TempDir::new().expect("tempdir");
        let (root, other) = (dir.path().join("project"), dir.path().join("other"));
        std::fs::create_dir_all(root.join(".burin")).expect("project");
        std::fs::create_dir(&other).expect("other");
        let old = now_secs() - STALE_AFTER_SECS - 60;
        for session in ["stale", "self"] {
            let body = serde_json::to_vec(&lease(session, 0, old, &[])).expect("lease");
            std::fs::write(other.join(format!("{session}.presence.json")), body).expect("write");
        }
        std::os::unix::fs::symlink(&other, root.join(AGENTS_DIR)).expect("link");
        let inside = std::fs::canonicalize(dir.path()).expect("temp folder");
        let target = std::fs::canonicalize(root.join(AGENTS_DIR)).expect("target");
        assert!(target.starts_with(inside));

        scan_live_peers(&root, "self");
        release(&root, &json!({ "session_id": "self" }));

        assert_eq!(std::fs::read_dir(&other).expect("other").count(), 2);
    }

    /// The race itself, on the real scan: a peer being rewritten survives a
    /// concurrent scanner.
    ///
    /// The unit case above proves the RULE; this proves the rule is enough
    /// under the interleaving that actually happened. A writer rewrites the
    /// lease with a plain truncating write — the shape a fixture or an
    /// outside tool uses — while a scanner runs the production
    /// `scan_live_peers` against it. Under the old prune the scanner unlinked
    /// the peer within a few hundred writes essentially every time; the file
    /// surviving all of them is the assertion.
    ///
    /// Bounded, not open-ended: a fixed number of writes and a scanner that
    /// stops with them, so this costs milliseconds and cannot hang.
    #[test]
    fn a_peer_rewritten_under_a_concurrent_scan_survives() {
        use std::sync::atomic::{AtomicBool, Ordering};
        use std::sync::Arc;

        let dir = TempDir::new().expect("tempdir");
        let root = dir.path().to_path_buf();
        ensure_agents_dir(&root).expect("agents dir");
        let peer = lease("rewritten-peer", current_pid(), now_secs(), &["src/a"]);
        write_lease(&root, &peer).expect("seed peer");
        let path = lease_path(&root, "rewritten-peer");

        let done = Arc::new(AtomicBool::new(false));
        let writer = {
            let (path, done) = (path.clone(), done.clone());
            std::thread::spawn(move || {
                let body = serde_json::to_vec_pretty(&peer).expect("serialize");
                for _ in 0..200 {
                    // Deliberately the NON-atomic write, with its two steps
                    // spelled out: truncate, then fill. The pause between them
                    // is the amplification — it does not invent the window, it
                    // holds it open for the length a loaded machine already
                    // produces, so this is a regression guard rather than a
                    // coin flip. Collapsed to a bare `fs::write` the same race
                    // still fires, but only about twice in ten runs.
                    if let Ok(handle) = std::fs::File::create(&path) {
                        std::thread::sleep(std::time::Duration::from_micros(200));
                        let _ = std::io::Write::write_all(&mut &handle, &body);
                    }
                }
                done.store(true, Ordering::Relaxed);
            })
        };

        let mut scans = 0_u32;
        while !done.load(Ordering::Relaxed) {
            let _ = scan_live_peers(&root, "self");
            scans += 1;
        }
        writer.join().expect("writer thread");

        assert!(scans > 0, "the scanner must have run at least once");
        assert!(
            path.exists(),
            "a peer being rewritten must survive {scans} concurrent scans; \
             unlinking it loses a live agent for the rest of the run"
        );
    }

    #[test]
    fn glob_overlap_basic() {
        assert!(globs_overlap("src/foo", "src/foo"));
        assert!(globs_overlap("src/foo/**", "src/foo/bar.rs"));
        assert!(globs_overlap("src/foo", "src/foo/bar.rs"));
        assert!(globs_overlap("src/**", "src/foo/bar.rs"));
        assert!(globs_overlap("src/*.rs", "src/main.rs"));
        assert!(!globs_overlap("src/foo", "src/bar"));
        assert!(!globs_overlap("src/foo/a.rs", "src/foo/b.rs"));
        assert!(!globs_overlap("docs/x", "src/foo"));
    }

    #[test]
    fn decide_no_peer_proceeds() {
        assert_eq!(decide(&[], &["src/foo".to_string()]), Verdict::Proceed);
    }

    #[test]
    fn decide_overlap_takes_worktree() {
        let peers = vec![lease("a", 1, now_secs(), &["src/foo/**"])];
        assert_eq!(
            decide(&peers, &["src/foo/bar.rs".to_string()]),
            Verdict::TakeWorktree
        );
    }

    #[test]
    fn decide_no_overlap_proceeds() {
        let peers = vec![lease("a", 1, now_secs(), &["src/foo/**"])];
        assert_eq!(
            decide(&peers, &["src/baz/qux.rs".to_string()]),
            Verdict::Proceed
        );
    }

    #[test]
    fn decide_peer_without_hotpaths_is_conservative() {
        // A peer that declared nothing might touch anything => overlap.
        let peers = vec![lease("a", 1, now_secs(), &[])];
        assert_eq!(
            decide(&peers, &["src/foo".to_string()]),
            Verdict::TakeWorktree
        );
    }

    #[test]
    fn stale_heartbeat_is_not_live() {
        let now = now_secs();
        // Alive pid (our own) but ancient heartbeat => not live.
        let l = lease(
            "a",
            current_pid(),
            now.saturating_sub(STALE_AFTER_SECS + 10),
            &[],
        );
        assert!(!l.is_live(now));
    }

    #[test]
    fn dead_pid_is_not_live() {
        let now = now_secs();
        // Fresh heartbeat but a pid that cannot exist => not live.
        let l = lease("a", i32::MAX, now, &[]);
        assert!(!l.is_live(now));
    }

    #[test]
    fn fresh_and_alive_is_live() {
        let now = now_secs();
        let l = lease("a", current_pid(), now, &[]);
        assert!(l.is_live(now));
    }

    #[test]
    fn scan_prunes_dead_and_stale() {
        let dir = TempDir::new().unwrap();
        let root = dir.path();
        std::fs::create_dir_all(agents_dir(root)).unwrap();
        let now = now_secs();

        // Dead pid, fresh heartbeat.
        write_lease(root, &lease("dead", i32::MAX, now, &["src/foo"])).unwrap();
        // Alive pid, stale heartbeat.
        write_lease(
            root,
            &lease(
                "stale",
                current_pid(),
                now.saturating_sub(STALE_AFTER_SECS + 5),
                &["src/foo"],
            ),
        )
        .unwrap();
        // Alive + fresh.
        write_lease(root, &lease("live", current_pid(), now, &["src/foo"])).unwrap();

        let peers = scan_live_peers(root, "me");
        let ids: Vec<&str> = peers.iter().map(|p| p.session_id.as_str()).collect();
        assert_eq!(ids, vec!["live"], "only the live peer survives");

        // The dead and stale files were pruned.
        assert!(!lease_path(root, "dead").exists());
        assert!(!lease_path(root, "stale").exists());
        assert!(lease_path(root, "live").exists());
    }

    #[test]
    fn scan_keeps_own_lease_even_if_stale() {
        let dir = TempDir::new().unwrap();
        let root = dir.path();
        let now = now_secs();
        // Our own lease, stale — must NOT be pruned by our own scan, and must not
        // appear as a peer.
        write_lease(
            root,
            &lease(
                "me",
                current_pid(),
                now.saturating_sub(STALE_AFTER_SECS + 5),
                &[],
            ),
        )
        .unwrap();
        let peers = scan_live_peers(root, "me");
        assert!(peers.is_empty());
        assert!(lease_path(root, "me").exists());
    }

    #[test]
    fn claim_proceeds_and_writes_lease_when_alone() {
        let dir = TempDir::new().unwrap();
        let root = dir.path();
        let out = claim(
            root,
            &json!({
                "op": "claim",
                "session_id": "solo",
                "surface": "headless",
                "hot_paths": ["src/foo/**"],
            }),
        );
        assert_eq!(out["verdict"], "proceed");
        assert!(lease_path(root, "solo").exists());
    }

    #[test]
    fn claim_force_proceeds_despite_overlap() {
        // The intent-handshake path: a live, overlapping peer is present, but the
        // caller passes `force: true` (because that peer answered `release`). The
        // claim must PROCEED in place and write my lease — NOT pivot — even though
        // `decide` would otherwise return `take_worktree`.
        let dir = TempDir::new().unwrap();
        let root = dir.path();
        // Seed a live, overlapping peer (our own pid + fresh heartbeat).
        write_lease(
            root,
            &lease("peer", current_pid(), now_secs(), &["src/foo/**"]),
        )
        .unwrap();
        let out = claim(
            root,
            &json!({
                "op": "claim",
                "session_id": "me",
                "surface": "headless",
                "hot_paths": ["src/foo/bar.rs"],
                "force": true,
            }),
        );
        assert_eq!(
            out["verdict"], "proceed",
            "force must proceed despite overlap"
        );
        assert!(
            lease_path(root, "me").exists(),
            "my lease was written in place"
        );
        // Without force, the SAME setup pivots — the conservative default.
        let dir2 = TempDir::new().unwrap();
        let root2 = dir2.path();
        // A non-git dir can't create a worktree, so the verdict is the pre-pivot
        // decision surfaced as request_permission — never `proceed`.
        write_lease(
            root2,
            &lease("peer", current_pid(), now_secs(), &["src/foo/**"]),
        )
        .unwrap();
        let out2 = claim(
            root2,
            &json!({
                "op": "claim",
                "session_id": "me",
                "surface": "headless",
                "hot_paths": ["src/foo/bar.rs"],
            }),
        );
        assert_ne!(
            out2["verdict"], "proceed",
            "without force, overlap never proceeds in place"
        );
    }

    #[test]
    fn heartbeat_refreshes_existing_lease() {
        let dir = TempDir::new().unwrap();
        let root = dir.path();
        let mut l = lease("h", current_pid(), now_secs().saturating_sub(5), &[]);
        l.heartbeat_at = now_secs().saturating_sub(5);
        write_lease(root, &l).unwrap();
        let before = read_lease(&lease_path(root, "h")).unwrap().heartbeat_at;
        let out = heartbeat(root, &json!({ "session_id": "h" }));
        assert_eq!(out["refreshed"], true);
        let after = read_lease(&lease_path(root, "h")).unwrap().heartbeat_at;
        assert!(after >= before);
    }

    #[test]
    fn concurrent_writes_are_atomic_per_file() {
        // Two threads each writing a DISTINCT session file must both land intact
        // (one-file-per-agent => no shared-document contention).
        let dir = TempDir::new().unwrap();
        let root = dir.path().to_path_buf();
        let r1 = root.clone();
        let r2 = root.clone();
        let t1 = std::thread::spawn(move || {
            for i in 0..50 {
                let _ = write_lease(&r1, &lease("alpha", current_pid(), now_secs() + i, &["a"]));
            }
        });
        let t2 = std::thread::spawn(move || {
            for i in 0..50 {
                let _ = write_lease(&r2, &lease("beta", current_pid(), now_secs() + i, &["b"]));
            }
        });
        t1.join().unwrap();
        t2.join().unwrap();
        // Both files parse cleanly (never half-written).
        assert!(read_lease(&lease_path(&root, "alpha")).is_some());
        assert!(read_lease(&lease_path(&root, "beta")).is_some());
    }

    #[test]
    fn sanitize_blocks_path_traversal() {
        // The security invariant: no path separators and no leading/trailing dots
        // ever survive, so a lease filename can't escape `.burin/agents/`.
        for evil in ["../../etc/passwd", "a/b", "..\\..\\x", "/abs/path"] {
            let s = sanitize(evil);
            assert!(!s.contains('/'), "no slash in {s:?}");
            assert!(!s.contains('\\'), "no backslash in {s:?}");
            assert!(!s.starts_with('.'), "no leading dot in {s:?}");
            assert!(!s.ends_with('.'), "no trailing dot in {s:?}");
        }
        assert_eq!(sanitize("a/b"), "a_b");
        assert_eq!(sanitize(""), "session");
        assert_eq!(sanitize("..."), "session");
        // A real session id round-trips unchanged.
        assert_eq!(sanitize("agent-a5f4-headless"), "agent-a5f4-headless");
    }
}
