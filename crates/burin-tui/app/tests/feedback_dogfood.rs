//! End-to-end dogfood of the rate-limited feedback substrate.
//!
//! Drives the real `append_feedback` writer against a real per-session
//! `.burin/conversations/<id>.feedback.jsonl`, asserting that:
//!   1. a thumbs-down lands with the portal-compatible schema and the canonical
//!      session id, and
//!   2. a rapid second submission is rejected with a clear rate-limit message.
//!
//! This is the proof for the foundation: feedback reuses the shared substrate
//! and the rate limit is enforced off the persisted `ts` values.

use std::fs;

use burin_tui_app::core::{append_feedback, FeedbackContext};
use serde_json::Value;

#[test]
fn feedback_lands_in_session_file_and_then_rate_limits() {
    let dir = tempfile::tempdir().expect("tempdir");
    let project = dir.path().to_string_lossy().into_owned();
    // A realistic harn-minted canonical session id (UUIDv7 shape).
    let session_id = "e513fee3-79a9-42f4-9fdf-80ab4bc317c3";

    // 1) A thumbs-down lands.
    let write = append_feedback(
        &project,
        Some(session_id),
        "bad",
        "agent looped on the same edit",
        &FeedbackContext::default(),
    )
    .expect("first feedback should land");
    let raw = fs::read_to_string(&write.path).expect("feedback file");
    let entry: Value = serde_json::from_str(raw.trim()).expect("jsonl entry");
    assert_eq!(entry["session_id"], session_id, "shares the canonical id");
    assert_eq!(entry["source"], "tui", "portal-compatible source tag");
    assert_eq!(entry["kind"], "bad", "thumbs-down recorded");
    assert!(
        write
            .path
            .to_string_lossy()
            .ends_with(&format!("{session_id}.feedback.jsonl")),
        "lands in the per-session feedback file"
    );

    // 2) A rapid second submission trips the harsh min-interval rate limit.
    let err = append_feedback(
        &project,
        Some(session_id),
        "bad",
        "again",
        &FeedbackContext::default(),
    )
    .expect_err("rapid resubmit should be rate limited");
    assert!(
        err.contains("Slow down"),
        "clear rate-limit message, got: {err}"
    );

    // The rejected submission did not append a second line.
    let after = fs::read_to_string(&write.path).expect("feedback file");
    assert_eq!(
        after.lines().filter(|line| !line.trim().is_empty()).count(),
        1,
        "rate-limited submission is not persisted"
    );
}
