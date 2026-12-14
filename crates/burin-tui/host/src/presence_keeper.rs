//! Keeps a claimed presence lease fresh for as long as the run is alive.
//!
//! A lease is only useful while it looks live: `presence_lease` treats a
//! heartbeat older than [`presence_lease::STALE_AFTER_SECS`] (30s) as dead and a
//! scanning peer PRUNES the file. The start-gate writes the lease once, so
//! without something refreshing it an agent goes stale roughly thirty seconds
//! into its own run — and since a headless boot takes 30-40s, an agent was
//! typically already invisible by the time a peer launched beside it finished
//! starting. The gate protected the first half-minute of a run and nothing after
//! (bc#6497).
//!
//! This lives in the host rather than on a pipeline turn boundary for two
//! reasons. The host already owns the run's identity and the lease file, so
//! there is no second place for the two to disagree. And the refresh is
//! wall-clock, so it survives a single model turn that runs longer than the
//! staleness window — a turn-boundary hook by construction cannot, and real
//! agent turns routinely exceed 30s.
//!
//! Started lazily by the first successful `claim`, so a run with the
//! default-OFF `agent.peer_coordination` flag never spawns the thread.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::JoinHandle;
use std::time::Duration;

use serde_json::{json, Value};

use crate::peer_message;
use crate::presence_lease;

/// How often to refresh. Comfortably inside the 30s staleness window with room
/// for a missed tick under load, and cheap: one small file rewrite.
const REFRESH_INTERVAL: Duration = Duration::from_secs(8);

/// How finely the thread wakes to notice a stop request, so a finishing run is
/// not held up for a whole refresh interval. Also the mailbox cadence: a peer's
/// `intent_query` waits ~2000ms for its answer, so servicing on this tick keeps
/// the reply well inside the querier's budget.
const STOP_POLL_INTERVAL: Duration = Duration::from_millis(200);

/// THE INVARIANT: no window of a live run ever exceeds the staleness window
/// without a refresh.
///
/// The keeper's worst case is one full interval plus the tick that notices it
/// elapsed, so that sum must stay under [`presence_lease::STALE_AFTER_SECS`].
/// Checked here rather than described in prose, so tuning either constant into
/// a gap where peers would read a live run as dead fails the build.
///
/// This covers the steady state. Boot is covered by the loop starting with a
/// full interval already elapsed, so the first refresh happens before the first
/// sleep — pinned by `keeper_refreshes_on_spawn_not_one_interval_later`.
const _: () = assert!(
    REFRESH_INTERVAL.as_millis() + STOP_POLL_INTERVAL.as_millis()
        < (presence_lease::STALE_AFTER_SECS as u128) * 1_000,
    "the refresh cadence must stay inside the staleness window"
);

/// A background refresher tied to one run's lease. Stops on drop.
#[derive(Debug)]
pub(crate) struct PresenceKeeper {
    session_id: String,
    stop: Arc<AtomicBool>,
    handle: Option<JoinHandle<()>>,
}

impl PresenceKeeper {
    /// Begin refreshing `session_id`'s lease under `project_root`.
    pub(crate) fn spawn(project_root: PathBuf, session_id: String) -> Self {
        let stop = Arc::new(AtomicBool::new(false));
        let thread_stop = Arc::clone(&stop);
        let thread_session = session_id.clone();
        let handle = std::thread::Builder::new()
            .name("burin-presence-keeper".to_string())
            .spawn(move || {
                let args = json!({ "session_id": thread_session });
                let mut since_refresh = REFRESH_INTERVAL;
                while !thread_stop.load(Ordering::Relaxed) {
                    if since_refresh >= REFRESH_INTERVAL {
                        since_refresh = Duration::ZERO;
                        // Best-effort: `heartbeat` is a no-op when the lease is
                        // gone (a peer pruned it, or the pivot re-homed it), and
                        // we deliberately do NOT recreate it — resurrecting a
                        // lease the owner released would advertise presence that
                        // no longer exists.
                        let _ = presence_lease::heartbeat(&project_root, &args);
                    }
                    answer_intent_queries(&project_root, &thread_session);
                    std::thread::sleep(STOP_POLL_INTERVAL);
                    since_refresh += STOP_POLL_INTERVAL;
                }
            })
            .ok();
        PresenceKeeper {
            session_id,
            stop,
            handle,
        }
    }

    /// The run identity this keeper refreshes.
    pub(crate) fn session_id(&self) -> &str {
        &self.session_id
    }
}

/// Answer any `intent_query` a peer addressed to me.
///
/// The querier asks whether I still need some contended paths and waits a bounded
/// ~2000ms. Nothing answered before bc#6497 — `respond_to_intent_queries` had no
/// call site on the product path — so every handshake burned its full budget and
/// returned "timeout", measured as 2038-2111ms of dead pre-turn latency per armed
/// run against 0ms with the flag off.
///
/// Answering here rather than in the pipeline uses better data: my lease's own
/// `hotPaths`. The Harn turn-boundary responder passed an EMPTY set, which means
/// "could touch anything" and therefore always answered "keep" regardless of what
/// was asked.
///
/// Note what this does and does not buy. It makes the answer honest and prompt,
/// but it rarely converts a pivot into a proceed: hot paths are seeded once from
/// the task and never narrow as the agent progresses, so a peer that overlapped
/// at claim time still overlaps when asked. Releasing on real progress needs the
/// agent to narrow its declared paths, which nothing does yet.
fn answer_intent_queries(project_root: &Path, me: &str) {
    let Ok(polled) = peer_message::dispatch(
        project_root,
        &json!({ "op": "poll", "session_id": me, "kind": "intent_query" }),
    ) else {
        return;
    };
    let Some(queries) = polled.get("messages").and_then(Value::as_array) else {
        return;
    };
    if queries.is_empty() {
        return;
    }
    let my_hot_paths = presence_lease::read_session_lease(project_root, me)
        .map(|lease| lease.hot_paths)
        .unwrap_or_default();

    for query in queries {
        let Some(asker) = query
            .get("from")
            .and_then(Value::as_str)
            .filter(|from| !from.is_empty())
        else {
            continue;
        };
        let queried: Vec<&str> = query
            .get("data")
            .and_then(|data| data.get("paths"))
            .and_then(Value::as_array)
            .map(|paths| paths.iter().filter_map(Value::as_str).collect())
            .unwrap_or_default();
        // An empty set on either side means "could touch anything", so it
        // overlaps — the same safety bias the gate applies.
        let still_need = my_hot_paths.is_empty()
            || queried.is_empty()
            || my_hot_paths.iter().any(|mine| {
                queried
                    .iter()
                    .any(|theirs| presence_lease::globs_overlap(mine, theirs))
            });
        let verdict = if still_need { "keep" } else { "release" };
        let _ = peer_message::dispatch(
            project_root,
            &json!({
                "op": "send",
                "from": me,
                "to": asker,
                "kind": "intent_verdict",
                "text": "Intent verdict for the queried paths.",
                "data": { "verdict": verdict },
                "reply_to": query.get("id").and_then(Value::as_str).unwrap_or(""),
            }),
        );
    }
}

impl Drop for PresenceKeeper {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::Relaxed);
        if let Some(handle) = self.handle.take() {
            let _ = handle.join();
        }
    }
}

#[cfg(test)]
mod tests {
    use std::time::Instant;

    use super::*;

    /// The keeper must move a claimed lease's `heartbeatAt` forward. Written
    /// against a backdated lease rather than by waiting out a real interval, so
    /// it asserts the refresh happened without racing whole-second timestamps.
    #[test]
    fn keeper_refreshes_a_backdated_lease() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let session = "keeper-session";

        // Claim through the real capability so the lease is shaped exactly as a
        // run's would be.
        presence_lease::claim(
            &root,
            &json!({
                "session_id": session,
                "surface": "headless",
                "hot_paths": ["src/foo.rs"],
            }),
        );
        let lease_path = root
            .join(".burin/agents")
            .join(format!("{session}.presence.json"));
        assert!(lease_path.exists(), "claim wrote a lease");

        // Backdate past the staleness window: this is the state a run reaches
        // ~30s in with nothing refreshing it.
        let mut lease: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&lease_path).unwrap()).unwrap();
        let stale_at = lease["heartbeatAt"].as_u64().unwrap() - 120;
        lease["heartbeatAt"] = json!(stale_at);
        std::fs::write(&lease_path, serde_json::to_vec(&lease).unwrap()).unwrap();

        let keeper = PresenceKeeper::spawn(root.clone(), session.to_string());
        assert_eq!(keeper.session_id(), session);

        let refreshed = (0..100).any(|_| {
            std::thread::sleep(Duration::from_millis(200));
            serde_json::from_slice::<serde_json::Value>(&std::fs::read(&lease_path).unwrap())
                .ok()
                .and_then(|value| value["heartbeatAt"].as_u64())
                .is_some_and(|beat| beat > stale_at)
        });
        assert!(
            refreshed,
            "the keeper must refresh a stale lease within a few intervals"
        );
        drop(keeper);
    }

    /// Boot half of the invariant: the FIRST refresh must land promptly, not one
    /// interval after spawn.
    ///
    /// `keeper_refreshes_a_backdated_lease` cannot see this — it polls for ~20s,
    /// so it passes either way. Verified by mutation: starting the loop at
    /// `Duration::ZERO` instead of `REFRESH_INTERVAL` (i.e. dropping the boot
    /// refresh) leaves that test green and turns this one red.
    ///
    /// It matters because a run claims its lease and then spends 30-40s in
    /// bring-up. If the first refresh waited a full interval, a claim inherited
    /// with an already-aging `heartbeatAt` could cross the staleness window
    /// during boot and peers would read a live run as dead — the exact
    /// invisibility that let two agents collide in bc#6497.
    #[test]
    fn keeper_refreshes_on_spawn_not_one_interval_later() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let session = "boot-refresh-session";

        presence_lease::claim(
            &root,
            &json!({
                "session_id": session,
                "surface": "headless",
                "hot_paths": ["src/foo.rs"],
            }),
        );
        let lease_path = root
            .join(".burin/agents")
            .join(format!("{session}.presence.json"));

        let mut lease: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&lease_path).unwrap()).unwrap();
        let stale_at = lease["heartbeatAt"].as_u64().unwrap() - 120;
        lease["heartbeatAt"] = json!(stale_at);
        std::fs::write(&lease_path, serde_json::to_vec(&lease).unwrap()).unwrap();

        let spawned = Instant::now();
        let keeper = PresenceKeeper::spawn(root.clone(), session.to_string());

        // Generous against a loaded machine, but far below REFRESH_INTERVAL, so
        // a keeper that waits out an interval before its first refresh fails.
        let deadline = Duration::from_secs(3);
        assert!(
            deadline < REFRESH_INTERVAL,
            "this test only discriminates while its deadline is inside one interval",
        );

        let mut refreshed_after = None;
        while spawned.elapsed() < deadline {
            let beat =
                serde_json::from_slice::<serde_json::Value>(&std::fs::read(&lease_path).unwrap())
                    .ok()
                    .and_then(|value| value["heartbeatAt"].as_u64());
            if beat.is_some_and(|beat| beat > stale_at) {
                refreshed_after = Some(spawned.elapsed());
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
        drop(keeper);

        assert!(
            refreshed_after.is_some(),
            "the keeper must refresh on spawn, within {deadline:?}, not one \
             REFRESH_INTERVAL ({REFRESH_INTERVAL:?}) later",
        );
    }

    /// Send an `intent_query` to `to` and wait for the keeper's reply, the way a
    /// querying peer's bounded poll does.
    fn ask_intent(root: &std::path::Path, from: &str, to: &str, paths: &[&str]) -> Option<String> {
        peer_message::dispatch(
            root,
            &json!({
                "op": "send",
                "from": from,
                "to": to,
                "kind": "intent_query",
                "data": { "paths": paths },
            }),
        )
        .unwrap();
        for _ in 0..50 {
            std::thread::sleep(Duration::from_millis(100));
            let polled = peer_message::dispatch(
                root,
                &json!({ "op": "poll", "session_id": from, "kind": "intent_verdict" }),
            )
            .unwrap();
            if let Some(verdict) = polled["messages"]
                .as_array()
                .and_then(|messages| messages.first())
                .and_then(|message| message["data"]["verdict"].as_str())
            {
                return Some(verdict.to_string());
            }
        }
        None
    }

    /// A peer asking about paths I still hold must get `keep` — promptly. Nothing
    /// answered at all before bc#6497, so every query burned its full ~2000ms
    /// budget and timed out.
    #[test]
    fn keeper_answers_an_overlapping_intent_query_with_keep() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        presence_lease::claim(
            &root,
            &json!({
                "session_id": "holder",
                "surface": "headless",
                "hot_paths": ["src/foo/**"],
            }),
        );
        let keeper = PresenceKeeper::spawn(root.clone(), "holder".to_string());
        assert_eq!(
            ask_intent(&root, "asker", "holder", &["src/foo/bar.rs"]).as_deref(),
            Some("keep"),
            "an overlapping query must be answered `keep`"
        );
        drop(keeper);
    }

    /// A peer asking about paths I do not hold gets `release`, so it can proceed
    /// in place instead of pivoting into a worktree it does not need.
    #[test]
    fn keeper_releases_paths_it_does_not_hold() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        presence_lease::claim(
            &root,
            &json!({
                "session_id": "holder",
                "surface": "headless",
                "hot_paths": ["src/foo/**"],
            }),
        );
        let keeper = PresenceKeeper::spawn(root.clone(), "holder".to_string());
        assert_eq!(
            ask_intent(&root, "asker", "holder", &["docs/unrelated.md"]).as_deref(),
            Some("release"),
            "a non-overlapping query must be answered `release`"
        );
        drop(keeper);
    }

    /// A lease that its owner released must stay released: refreshing it would
    /// advertise an agent that is no longer there.
    #[test]
    fn keeper_does_not_recreate_a_removed_lease() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_path_buf();
        let session = "gone-session";
        presence_lease::claim(
            &root,
            &json!({ "session_id": session, "surface": "headless", "hot_paths": [] }),
        );
        let lease_path = root
            .join(".burin/agents")
            .join(format!("{session}.presence.json"));
        std::fs::remove_file(&lease_path).unwrap();

        let keeper = PresenceKeeper::spawn(root.clone(), session.to_string());
        std::thread::sleep(REFRESH_INTERVAL + Duration::from_millis(500));
        assert!(
            !lease_path.exists(),
            "a removed lease must not come back from the keeper"
        );
        drop(keeper);
    }
}
