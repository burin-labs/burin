//! `peer_message` — a per-recipient structured mailbox so two agents sharing
//! one machine/checkout can exchange addressed messages, productizing the ad-hoc
//! `~/.burin/coordination/*.ndjson` channel into a first-class, agent-readable
//! transport.
//!
//! This is the local backend of the Agent Coordination Protocol
//! (`docs/design/agent-coordination-protocol.md`). It deliberately mirrors the
//! sibling `presence_lease` substrate: a DIRECTORY of one-file-per-message under
//! each recipient's inbox, so a sender only ever writes the recipient's files and
//! the recipient only ever reads/removes its own — no multi-writer contention on
//! any single document, the exact invariant the lease relies on.
//!
//! ```text
//! <project_root>/.burin/agents/
//!   <session>.presence.json     // #3092 discovery lease (sibling module)
//!   <session>.inbox/            // this session's mailbox
//!     <msg-id>.json             // one A2A-Message-shaped envelope per file
//! ```
//!
//! The envelope (see the design doc §5) lifts the ndjson channel's message kinds
//! (`log`/`msg`/`question`/`handoff`/`hw`/`done`) plus the two new coordination
//! kinds (`intent_query`/`intent_verdict`/`offboard`) into one structured shape, addressed
//! by SessionFoundation session id rather than the hard-coded `claude`/`codex`
//! names. It is A2A-`Message`-shaped (an `id`, `from`/`to`, a `kind`, and a
//! text/data body).
//!
//! Local trust: mailboxes live under the gitignored `.burin/` substrate, the
//! same trust boundary as the presence lease and credential store.

use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

use crate::presence_lease::{agents_dir, sanitize};

/// One coordination message. A2A-`Message`-shaped: an id, a sender/recipient,
/// a kind, and a text/data body. Unknown future fields round-trip via
/// `#[serde(flatten)]`-free tolerance (extra keys are simply dropped on read,
/// which is fine for a best-effort coordination channel).
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
pub struct PeerMessage {
    /// Message id (uuid). Doubles as the inbox filename stem and the reply anchor.
    pub id: String,
    /// Sender session id (SessionFoundation id).
    pub from: String,
    /// Recipient session id (SessionFoundation id).
    pub to: String,
    /// Unix seconds the message was sent.
    pub ts: u64,
    /// `log` | `msg` | `question` | `handoff` | `hw` | `done` |
    /// `intent_query` | `intent_verdict` | `offboard`.
    pub kind: String,
    /// Human-readable body (the A2A text Part).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub text: String,
    /// Optional cross-references (PR numbers, file:line, ...).
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub refs: Vec<String>,
    /// Optional structured payload (the A2A data Part). For `intent_query` this
    /// carries `{ "paths": [...] }`; for `intent_verdict`, `{ "verdict": "..." }`.
    #[serde(default, skip_serializing_if = "Value::is_null")]
    pub data: Value,
    /// Optional id of the message this replies to (replaces the ndjson
    /// "reference the other line's ts" convention).
    #[serde(default, skip_serializing_if = "String::is_empty")]
    pub reply_to: String,
}

/// Seconds since the Unix epoch (saturating; never panics).
fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Absolute path to a session's inbox directory.
fn inbox_dir(project_root: &Path, session_id: &str) -> PathBuf {
    agents_dir(project_root).join(inbox_name(session_id))
}

fn inbox_name(session_id: &str) -> String {
    format!("{}.inbox", sanitize(session_id))
}

/// Absolute path to one message file inside a recipient's inbox. The message id
/// is sanitized so it is always a safe single filename component.
fn message_path(project_root: &Path, to: &str, message_id: &str) -> PathBuf {
    inbox_dir(project_root, to).join(format!("{}.json", sanitize(message_id)))
}

/// Write `message` into the recipient's inbox, so a recipient polling its inbox
/// never reads a half-written message.
fn write_message(project_root: &Path, message: &PeerMessage) -> std::io::Result<PathBuf> {
    burin_tui_util::burin_dir::ensure_project_burin_subdir(
        project_root,
        Path::new("agents").join(inbox_name(&message.to)),
    )?;
    let path = message_path(project_root, &message.to, &message.id);
    burin_tui_durable_file::replace_json(&path, message)?;
    Ok(path)
}

/// Read every message in `session`'s inbox, sorted by `ts` then `id` (stable).
/// Corrupt files are skipped (best-effort).
fn read_inbox(project_root: &Path, session: &str) -> Vec<(PathBuf, PeerMessage)> {
    let dir = inbox_dir(project_root, session);
    let mut out: Vec<(PathBuf, PeerMessage)> = Vec::new();
    // Files behind a link are not this session's messages, and reading the
    // inbox deletes them.
    let inbox = Path::new("agents").join(inbox_name(session));
    if burin_tui_util::burin_dir::linked_folder(project_root, inbox).is_some() {
        return out;
    }
    let entries = match std::fs::read_dir(&dir) {
        Ok(entries) => entries,
        Err(_) => return out,
    };
    for entry in entries.flatten() {
        let path = entry.path();
        let name = match path.file_name().and_then(|n| n.to_str()) {
            Some(n) => n,
            None => continue,
        };
        // Skip in-flight temp files and non-message files.
        if !name.ends_with(".json") || name.contains(".json.tmp.") {
            continue;
        }
        if let Ok(bytes) = burin_tui_durable_file::read(&path) {
            if let Ok(msg) = serde_json::from_slice::<PeerMessage>(&bytes) {
                out.push((path, msg));
            }
        }
    }
    out.sort_by(|a, b| a.1.ts.cmp(&b.1.ts).then_with(|| a.1.id.cmp(&b.1.id)));
    out
}

pub(crate) fn string_list(value: Option<&Value>) -> Vec<String> {
    value
        .and_then(Value::as_array)
        .map(|arr| {
            arr.iter()
                .filter_map(Value::as_str)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

// ---------------------------------------------------------------------------
// Host-capability entry points (`project.peer_message`), dispatched on `op`.
// ---------------------------------------------------------------------------

#[derive(Debug, Clone, Copy)]
enum PeerMessageOperation {
    Peek,
    Poll,
    Send,
}

impl PeerMessageOperation {
    fn parse(value: Option<&Value>) -> Result<Self, String> {
        match value {
            None => Ok(Self::Peek),
            Some(Value::String(operation)) if operation == "peek" => Ok(Self::Peek),
            Some(Value::String(operation)) if operation == "poll" => Ok(Self::Poll),
            Some(Value::String(operation)) if operation == "send" => Ok(Self::Send),
            Some(Value::String(operation)) => {
                Err(format!("unknown peer message operation: {operation}"))
            }
            Some(_) => Err("project.peer_message op must be a string".to_string()),
        }
    }
}

fn required_identity<'a>(args: &'a Value, key: &str) -> Result<&'a str, String> {
    args.get(key)
        .and_then(Value::as_str)
        .filter(|identity| !identity.trim().is_empty())
        .ok_or_else(|| format!("project.peer_message requires a non-empty {key}"))
}

fn message_from_args(args: &Value) -> Result<PeerMessage, String> {
    let from = required_identity(args, "from")?;
    let to = required_identity(args, "to")?;
    let kind = args.get("kind").and_then(Value::as_str).unwrap_or("msg");
    let id = args
        .get("id")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(new_message_id);
    Ok(PeerMessage {
        id,
        from: from.to_string(),
        to: to.to_string(),
        ts: now_secs(),
        kind: kind.to_string(),
        text: args
            .get("text")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
        refs: string_list(args.get("refs")),
        data: args.get("data").cloned().unwrap_or(Value::Null),
        reply_to: args
            .get("reply_to")
            .and_then(Value::as_str)
            .unwrap_or("")
            .to_string(),
    })
}

/// `op: "send"` — deliver a message to a peer's inbox. Args: `from`, `to`,
/// `kind`, and optional `text`/`refs`/`data`/`reply_to`/`id`. Returns the
/// message id and whether delivery succeeded.
fn send(project_root: &Path, args: &Value) -> Result<Value, String> {
    let message = message_from_args(args)?;
    Ok(match write_message(project_root, &message) {
        Ok(path) => json!({
            "sent": true,
            "id": message.id,
            "transport": "local",
            "path": path.to_string_lossy(),
        }),
        Err(error) => json!({ "sent": false, "id": message.id, "error": error.to_string() }),
    })
}

/// Deliver one deterministic coordination message through the same mailbox
/// exposed to Harn as `project.peer_message`. Lifecycle code uses this after a
/// spend cap closes, avoiding another Harn turn merely to report that the lane
/// stopped.
pub fn send_from_process(project_root: &Path, args: &Value) -> Value {
    send(project_root, args).unwrap_or_else(|error| json!({ "sent": false, "error": error }))
}

/// `op: "poll"` — read AND remove all messages addressed to `session`, returning
/// them in `ts` order. Read-and-remove gives at-least-once delivery with no
/// redelivery, matching the ndjson "tail + track last ts" model. An optional
/// `kind` filter returns (and removes) only messages of that kind.
fn poll(project_root: &Path, args: &Value) -> Value {
    let session = args.get("session_id").and_then(Value::as_str).unwrap_or("");
    if session.is_empty() {
        return json!({ "messages": [] });
    }
    let kind_filter = args
        .get("kind")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    let mut delivered: Vec<Value> = Vec::new();
    for (path, msg) in read_inbox(project_root, session) {
        if let Some(want) = kind_filter {
            if msg.kind != want {
                continue;
            }
        }
        // Remove first so a crash mid-loop can't redeliver, then surface it.
        let _ = std::fs::remove_file(&path);
        delivered.push(serde_json::to_value(&msg).unwrap_or(Value::Null));
    }
    json!({ "messages": delivered })
}

/// `op: "peek"` — read messages WITHOUT removing them (for the `/coord` UI and
/// debugging). Same optional `kind` filter as `poll`.
fn peek(project_root: &Path, args: &Value) -> Value {
    let session = args.get("session_id").and_then(Value::as_str).unwrap_or("");
    if session.is_empty() {
        return json!({ "messages": [] });
    }
    let kind_filter = args
        .get("kind")
        .and_then(Value::as_str)
        .filter(|s| !s.is_empty());
    let messages: Vec<Value> = read_inbox(project_root, session)
        .into_iter()
        .filter(|(_, m)| kind_filter.map(|k| m.kind == k).unwrap_or(true))
        .map(|(_, m)| serde_json::to_value(&m).unwrap_or(Value::Null))
        .collect();
    json!({ "messages": messages })
}

/// Mint a fresh message id. Uses a time-ordered prefix so inbox files sort
/// roughly chronologically even before parsing, plus a pid/nonce suffix for
/// uniqueness within a second.
fn new_message_id() -> String {
    static COUNTER: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);
    let n = COUNTER.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    format!("{}-{}-{}", now_secs(), std::process::id(), n)
}

/// Dispatch a `project.peer_message` call by its `op` field.
pub fn dispatch(project_root: &Path, args: &Value) -> Result<Value, String> {
    let operation = PeerMessageOperation::parse(args.get("op"))?;
    match operation {
        PeerMessageOperation::Send => send(project_root, args),
        PeerMessageOperation::Poll => {
            required_identity(args, "session_id")?;
            Ok(poll(project_root, args))
        }
        PeerMessageOperation::Peek => {
            required_identity(args, "session_id")?;
            Ok(peek(project_root, args))
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn tmp_root() -> burin_tui_util::test_dir::TestDir {
        burin_tui_util::test_dir::TestDir::new("burin-peer-msg-")
    }

    #[cfg(unix)]
    #[test]
    fn an_inbox_that_is_a_link_is_neither_written_nor_emptied() {
        let root = tmp_root();
        let to_b = json!({ "op": "send", "from": "a", "to": "b", "kind": "log", "text": "one" });
        dispatch(&root, &to_b).expect("send");
        let other = root.join("other");
        std::fs::rename(inbox_dir(&root, "b"), &other).expect("move the inbox away");
        std::os::unix::fs::symlink(&other, inbox_dir(&root, "b")).expect("link");
        let inside = std::fs::canonicalize(&*root).expect("temp folder");
        let target = std::fs::canonicalize(inbox_dir(&root, "b")).expect("target");
        assert!(target.starts_with(inside));

        let sent = dispatch(&root, &to_b);
        let polled = poll(&root, &json!({ "session_id": "b" }));

        assert_eq!(polled, json!({ "messages": [] }), "{sent:?}");
        assert_eq!(std::fs::read_dir(&other).expect("other").count(), 1);
    }

    #[test]
    fn send_then_poll_delivers_once_in_ts_order() {
        let root = tmp_root();
        // Two messages to the same recipient.
        send_from_process(
            &root,
            &json!({ "op": "send", "from": "a", "to": "b", "kind": "log", "text": "first" }),
        );
        send_from_process(
            &root,
            &json!({ "op": "send", "from": "a", "to": "b", "kind": "msg", "text": "second" }),
        );
        // B polls and gets both, removed.
        let out = poll(&root, &json!({ "op": "poll", "session_id": "b" }));
        let msgs = out.get("messages").and_then(Value::as_array).unwrap();
        assert_eq!(msgs.len(), 2, "both messages delivered");
        // A second poll is empty (read-and-remove, no redelivery).
        let again = poll(&root, &json!({ "op": "poll", "session_id": "b" }));
        assert_eq!(
            again
                .get("messages")
                .and_then(Value::as_array)
                .unwrap()
                .len(),
            0,
            "no redelivery after poll"
        );
    }

    #[test]
    fn peek_does_not_remove() {
        let root = tmp_root();
        send_from_process(
            &root,
            &json!({ "op": "send", "from": "a", "to": "b", "kind": "log", "text": "x" }),
        );
        let peeked = peek(&root, &json!({ "op": "peek", "session_id": "b" }));
        assert_eq!(
            peeked
                .get("messages")
                .and_then(Value::as_array)
                .unwrap()
                .len(),
            1
        );
        // Still there after peek.
        let polled = poll(&root, &json!({ "op": "poll", "session_id": "b" }));
        assert_eq!(
            polled
                .get("messages")
                .and_then(Value::as_array)
                .unwrap()
                .len(),
            1,
            "peek left the message in the inbox"
        );
    }

    #[test]
    fn kind_filter_only_takes_matching() {
        let root = tmp_root();
        send_from_process(
            &root,
            &json!({ "op": "send", "from": "a", "to": "b", "kind": "intent_query", "data": {"paths": ["src/foo"]} }),
        );
        send_from_process(
            &root,
            &json!({ "op": "send", "from": "a", "to": "b", "kind": "log", "text": "noise" }),
        );
        let out = poll(
            &root,
            &json!({ "op": "poll", "session_id": "b", "kind": "intent_query" }),
        );
        let msgs = out.get("messages").and_then(Value::as_array).unwrap();
        assert_eq!(msgs.len(), 1, "only the intent_query is taken");
        assert_eq!(
            msgs[0].get("kind").and_then(Value::as_str),
            Some("intent_query")
        );
        // The log is still there.
        let rest = peek(&root, &json!({ "op": "peek", "session_id": "b" }));
        assert_eq!(
            rest.get("messages")
                .and_then(Value::as_array)
                .unwrap()
                .len(),
            1
        );
    }

    #[test]
    fn intent_handshake_round_trips_through_mailbox() {
        let root = tmp_root();
        // A queries B about contended paths.
        let sent = send_from_process(
            &root,
            &json!({
                "op": "send", "from": "agent-a", "to": "agent-b",
                "kind": "intent_query",
                "data": { "paths": ["src/foo/**"] }
            }),
        );
        let query_id = sent.get("id").and_then(Value::as_str).unwrap().to_string();
        // B reads the query.
        let b_in = poll(&root, &json!({ "op": "poll", "session_id": "agent-b" }));
        let q = &b_in.get("messages").and_then(Value::as_array).unwrap()[0];
        assert_eq!(q.get("kind").and_then(Value::as_str), Some("intent_query"));
        // B replies release, anchored to the query id.
        send_from_process(
            &root,
            &json!({
                "op": "send", "from": "agent-b", "to": "agent-a",
                "kind": "intent_verdict",
                "reply_to": query_id,
                "data": { "verdict": "release" }
            }),
        );
        // A reads the verdict.
        let a_in = poll(&root, &json!({ "op": "poll", "session_id": "agent-a" }));
        let v = &a_in.get("messages").and_then(Value::as_array).unwrap()[0];
        assert_eq!(
            v.get("kind").and_then(Value::as_str),
            Some("intent_verdict")
        );
        assert_eq!(
            v.get("data")
                .and_then(|d| d.get("verdict"))
                .and_then(Value::as_str),
            Some("release")
        );
        assert_eq!(
            v.get("reply_to").and_then(Value::as_str),
            Some(query_id.as_str())
        );
    }

    #[test]
    fn missing_recipient_is_rejected() {
        let root = tmp_root();
        let out = send_from_process(&root, &json!({ "op": "send", "from": "a", "kind": "log" }));
        assert_eq!(out.get("sent").and_then(Value::as_bool), Some(false));
    }

    #[test]
    fn recipient_id_is_sanitized_no_traversal() {
        let root = tmp_root();
        // A malicious recipient id must not escape the agents dir.
        send_from_process(
            &root,
            &json!({ "op": "send", "from": "a", "to": "../../etc/evil", "kind": "log", "text": "x" }),
        );
        // The message lands under .burin/agents/, sanitized — never outside root.
        let agents = root.join(".burin/agents");
        let mut found_outside = false;
        for entry in std::fs::read_dir(&root).unwrap().flatten() {
            if entry.file_name() == *"etc" {
                found_outside = true;
            }
        }
        assert!(!found_outside, "recipient id must not traverse out of root");
        assert!(agents.exists(), "message stored under .burin/agents");
    }
}
