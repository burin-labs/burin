use std::path::Path;

use rusqlite::{Connection, OpenFlags};
use serde_json::{json, Value};

fn read_events(path: &Path) -> Vec<(u64, Value)> {
    let db = Connection::open_with_flags(path, OpenFlags::SQLITE_OPEN_READ_ONLY)
        .expect("read existing durable control journal");
    let mut query = db
        .prepare("SELECT event_id, payload_json FROM session_events ORDER BY event_id")
        .unwrap();
    query
        .query_map([], |row| {
            let id: i64 = row.get(0)?;
            let body: String = row.get(1)?;
            Ok((
                u64::try_from(id).expect("nonnegative durable event id"),
                serde_json::from_str(&body).expect("stored event JSON"),
            ))
        })
        .unwrap()
        .map(Result::unwrap)
        .collect()
}

pub(super) fn has_accepted_goal(project: &Path, objective: &str) -> bool {
    read_events(&project.join(".harn/session-store.sqlite"))
        .iter()
        .any(|(_, row)| {
            let control = &row["transcript_event"];
            control["schema"] == "harn.session.control.v1"
                && matches!(control["action"].as_str(), Some("steer" | "interrupt"))
                && control["goal"]["objective"] == objective
        })
}

pub(super) fn has_accepted_steer(project: &Path) -> bool {
    read_events(&project.join(".harn/session-store.sqlite"))
        .iter()
        .any(|(_, row)| {
            let control = &row["transcript_event"];
            control["schema"] == "harn.session.control.v1" && control["action"] == "steer"
        })
}

pub(super) fn accepted_stop_order(project: &Path, value: &Value) -> Value {
    let path = Path::new(
        value["conversation_artifacts"]["session_store"]
            .as_str()
            .expect("session store"),
    )
    .canonicalize()
    .expect("existing durable session store");
    assert!(path.starts_with(project.canonicalize().unwrap()));
    let events = read_events(&path);
    let stops: Vec<_> = events
        .iter()
        .filter(|(_, row)| {
            row["transcript_event"]["schema"] == "harn.session.control.v1"
                && row["transcript_event"]["action"] == "stop"
        })
        .collect();
    assert_eq!(stops.len(), 1, "exactly one measured typed stop event");
    let stop = stops[0].0;
    let calls: Vec<_> = events
        .iter()
        .filter(|(_, row)| row["transcript_event"]["kind"] == "tool_call")
        .map(|(id, row)| {
            json!({"eventId": id, "callId": row["transcript_event"]["metadata"]["tool_call_id"],
                               "name": row["transcript_event"]["metadata"]["tool_name"]})
        })
        .collect();
    assert!(
        !calls.is_empty(),
        "the same durable path must measure actual tool admissions"
    );
    let order = json!({"stopAcceptanceEvent": stop, "toolAdmissions": calls});
    assert!(
        calls
            .iter()
            .all(|row| row["eventId"].as_u64().unwrap() < stop),
        "no tool may be admitted after the accepted stop: {order}"
    );
    order
}
