use super::*;
use crate::session_catalog::load_project_sessions;
use crate::usage_store::UsageCheckpoint;
use harn_session_store::SessionStore;

fn persist_headless_conversation(
    project_root: &str,
    record: &ConversationMetadata<'_>,
    facts: &ConversationTurnFacts<'_>,
) -> anyhow::Result<ConversationArtifacts> {
    super::persist_headless_conversation(
        project_root,
        &canonical_session_store_path(project_root),
        record,
        facts,
    )
}

#[test]
fn headless_completion_receipt_is_a_durable_attribute_even_when_absent() {
    for receipt in [
        Some(serde_json::json!({"schema": "burin.completion_receipt.v1", "gate_passed": false})),
        None,
    ] {
        let root = tempfile::tempdir().expect("root");
        let project = root.path().to_string_lossy().into_owned();
        persist_headless_conversation(
            &project,
            &ConversationMetadata {
                session_id: "receipt-persistence",
                parent_session_id: None,
                task: "Inspect the result",
                provider: "mock",
                model: "mock-model",
                input_tokens: 0,
                output_tokens: 0,
                pipeline_logs: &[],
                pipeline_logs_dropped: 0,
            },
            &ConversationTurnFacts {
                completion_receipt: receipt.as_ref(),
                ..Default::default()
            },
        )
        .expect("persist turn");
        let store =
            open_canonical_store(canonical_session_store_path(&project)).expect("reopen store");
        let meta = block_on(store.describe("receipt-persistence")).expect("read durable metadata");
        assert_eq!(
            meta.attributes.get("completion_receipt"),
            Some(&receipt.unwrap_or(serde_json::Value::Null))
        );
    }
}

#[test]
fn persistence_updates_metadata_without_legacy_artifacts() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let seed = InteractiveConversationSeed {
        session_id: "session-1",
        parent_session_id: Some("parent"),
        title: None,
        provider: "openai",
        model: "gpt",
        source: "tui",
    };
    let artifacts =
        persist_interactive_session_open(&project, &seed).expect("canonical persistence");
    assert!(artifacts.store_path.ends_with(".harn/session-store.sqlite"));
    assert!(!crate::session_catalog::conversations_dir(&project).exists());

    let catalog = load_project_sessions(&project, 50).expect("catalog");
    assert_eq!(catalog.entries.len(), 1);
    assert_eq!(
        catalog.entries[0].parent_session_id.as_deref(),
        Some("parent")
    );
    assert_eq!(catalog.entries[0].status.as_deref(), Some("open"));
}

#[test]
fn headless_persistence_closes_the_session_without_claiming_a_finish() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let artifacts = persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "session-headless",
            parent_session_id: None,
            task: "ship it",
            provider: "fixture",
            model: "fixture-fast",
            input_tokens: 1,
            output_tokens: 2,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts::default(),
    )
    .expect("headless persistence");
    assert!(artifacts.store_path.is_file());

    let catalog = load_project_sessions(&project, 50).expect("catalog");
    assert_eq!(catalog.entries.len(), 1);
    // bc#8362. This turn recorded nothing about how it ended and no run record
    // was projected for it, so the catalog has no evidence of a finish. Closing
    // the session is not that evidence.
    assert_eq!(catalog.entries[0].status.as_deref(), Some("unknown"));
    assert_eq!(catalog.entries[0].model.as_deref(), Some("fixture-fast"));

    let store = open_canonical_store(&artifacts.store_path).expect("open canonical store");
    let meta = block_on(store.describe("session-headless")).expect("describe session");
    assert_eq!(meta.attributes["source"], "burin-headless");
    assert_eq!(
        meta.attributes["source_version"],
        crate::product_info::version()
    );
    assert_eq!(
        meta.attributes["harn_version"],
        crate::product_info::linked_harn().version
    );
}

#[test]
fn invalid_canonical_evidence_fails_before_session_creation() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let checkpoints = [UsageCheckpoint {
        totals: crate::usage_store::UsageTotals {
            input_tokens: 1,
            output_tokens: 1,
            cost_usd: 0.001,
            ..Default::default()
        },
        provider: Some("openai".to_string()),
        model: None,
        llm_calls: 1,
        llm_call_attempts: 1,
        ..Default::default()
    }];
    let error = persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "invalid-evidence",
            parent_session_id: None,
            task: "test",
            provider: "openai",
            model: "gpt-5.6-luna",
            input_tokens: 1,
            output_tokens: 1,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts {
            usage_checkpoints: &checkpoints,
            ..Default::default()
        },
    )
    .expect_err("missing checkpoint model must fail closed");
    assert!(error.to_string().contains("provider and model"));
    assert!(
        !canonical_session_store_path(&project).exists(),
        "invalid evidence must fail before creating a partial saved session"
    );
}

#[test]
fn headless_finalization_preserves_journaled_messages_without_terminal_duplicates() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let store =
        open_canonical_store(canonical_session_store_path(&project)).expect("canonical store");
    block_on(store.create(harn_session_store::CreateSession {
        id: Some("journaled-messages".to_string()),
        ..Default::default()
    }))
    .expect("create runtime session");
    let mut original_ids = Vec::new();
    for (role, text) in [
        ("user", "Inspect the source."),
        ("assistant", "I will read it."),
    ] {
        let event = block_on(store.append(
            "journaled-messages",
            harn_session_store::AppendEvent::new(
                SessionEventKind::Message,
                serde_json::json!({
                    "transcript_event": {
                        "kind": "message", "role": role, "visibility": "public", "text": text,
                    },
                }),
            ),
        ))
        .expect("journal public message");
        original_ids.push(event.event_id);
    }
    block_on(store.append(
        "journaled-messages",
        harn_session_store::AppendEvent::new(
            SessionEventKind::ToolResult,
            serde_json::json!({"transcript_event": {"text": "known source contents"}}),
        ),
    ))
    .expect("journal tool result after narration");

    persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "journaled-messages",
            parent_session_id: None,
            task: "Inspect the source.",
            provider: "mock",
            model: "mock",
            input_tokens: 0,
            output_tokens: 0,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts::default(),
    )
    .expect("finalize host facts");
    let events = block_on(store.read(
        "journaled-messages",
        harn_session_store::ReadRange::default(),
    ))
    .expect("read finalized session")
    .events;
    let message_ids = events
        .iter()
        .filter(|event| event.kind == SessionEventKind::Message)
        .map(|event| event.event_id)
        .collect::<Vec<_>>();
    assert_eq!(original_ids.len(), 2, "the runtime messages must exist");
    assert_eq!(
        message_ids, original_ids,
        "finalization must not append message copies"
    );
}

fn persisted_agent_fact_events() -> Vec<harn_session_store::StoredEvent> {
    use harn_session_store::ReadRange;

    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let stance_transitions = vec![serde_json::json!({
        "phase": "escape",
        "escape_tool": "run",
        "allowed_tools": ["run", "edit"],
        "reason": "verification required",
    })];
    let skill_states = vec![serde_json::json!({
        "name": "rust-testing",
        "state": "loaded",
        "eligible": true,
        "shown": true,
        "omitted": false,
        "loaded": true,
        "allowed_tools": ["run"],
        "iteration": 2,
    })];
    let budget_exhausted = serde_json::json!({"kind": "llm_cost_usd", "cost_usd": 1.25});
    let terminal_outcome = serde_json::json!({"kind": "policy_stop", "reason": "budget"});
    let checkpoints = vec![
        UsageCheckpoint {
            totals: crate::usage_store::UsageTotals {
                input_tokens: 40,
                output_tokens: 10,
                cache_read_tokens: 5,
                cache_write_tokens: 2,
                cost_usd: 0.02,
                ..Default::default()
            },
            provider: Some("openai".to_string()),
            model: Some("gpt-5.6".to_string()),
            cache_supported: Some(true),
            llm_calls: 1,
            llm_call_attempts: 1,
            tool_calls: 2,
            elapsed_ms: 125,
            ..Default::default()
        },
        UsageCheckpoint {
            totals: crate::usage_store::UsageTotals {
                input_tokens: 90,
                output_tokens: 30,
                cache_read_tokens: 8,
                cache_write_tokens: 3,
                cost_usd: 0.05,
                cost_is_floor: true,
            },
            provider: Some("openai".to_string()),
            model: Some("gpt-5.6".to_string()),
            cache_supported: Some(true),
            llm_calls: 2,
            llm_call_attempts: 2,
            tool_calls: 3,
            elapsed_ms: 250,
            ..Default::default()
        },
    ];
    persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "sess-agent-facts",
            parent_session_id: None,
            task: "persist every reduced agent fact",
            provider: "openai",
            model: "gpt-5.6",
            input_tokens: 90,
            output_tokens: 30,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts {
            stance_transitions: &stance_transitions,
            skill_states: &skill_states,
            incomplete_reason: Some("inactivity_timeout_with_terminal_status"),
            end_reason: None,
            outcome_kind: Some("budget_exhausted"),
            terminal_class: Some("budget_exhausted"),
            error: Some("budget exhausted Authorization: Bearer turn-secret"),
            budget_exhausted: Some(&budget_exhausted),
            terminal_outcome: Some(&terminal_outcome),
            run_final_status: Some("failed"),
            completion_receipt: None,
            sandbox_policy: None,
            usage_checkpoints: &checkpoints,
            tool_call_events: &[],
        },
    )
    .expect("persist canonical agent facts");

    let store =
        open_canonical_store(canonical_session_store_path(&project)).expect("open canonical store");
    block_on(store.read("sess-agent-facts", ReadRange::default()))
        .expect("read canonical events")
        .events
        .into_iter()
        .filter(|event| {
            matches!(
                &event.kind,
                SessionEventKind::Custom { custom_type }
                    if custom_type == USAGE_CHECKPOINT_EVENT_TYPE
                        || custom_type == AGENT_TURN_EVENT_TYPE
            )
        })
        .collect()
}

#[test]
fn persists_stance_transitions_for_portal_and_replay() {
    let events = persisted_agent_fact_events();
    assert_eq!(
        events[2].payload["stance_transitions"][0]["escape_tool"],
        "run"
    );
    assert_eq!(
        events[2].payload["stance_transitions"][0]["allowed_tools"][1],
        "edit"
    );
}

#[test]
fn persists_skill_states_for_portal_and_replay() {
    let events = persisted_agent_fact_events();
    assert_eq!(events[2].payload["skill_states"][0]["name"], "rust-testing");
    assert_eq!(events[2].payload["skill_states"][0]["iteration"], 2);
}

#[test]
fn headless_checkpoints_become_progressive_usage_events() {
    let events = persisted_agent_fact_events();
    assert_eq!(events.len(), 3);
    assert_eq!(
        events[0].kind,
        SessionEventKind::Custom {
            custom_type: USAGE_CHECKPOINT_EVENT_TYPE.to_string(),
        }
    );
    assert_eq!(events[0].payload["sequence"], 0);
    assert_eq!(events[0].payload["elapsed_ms"], 125);
    assert_eq!(events[0].payload["usage"]["input_tokens"], 40);
    assert_eq!(events[1].payload["sequence"], 1);
    assert_eq!(events[1].payload["elapsed_ms"], 250);
    assert_eq!(events[1].payload["usage"]["input_tokens"], 90);
}

#[test]
fn an_unpriced_checkpoint_persists_its_cost_as_unknown_with_the_floor() {
    let events = persisted_agent_fact_events();
    assert_eq!(events[0].payload["usage"]["cost_usd"], 0.02);
    assert_eq!(events[0].payload["usage"]["known_cost_usd"], 0.02);
    assert!(events[1].payload["usage"]["cost_usd"].is_null());
    assert_eq!(events[1].payload["usage"]["known_cost_usd"], 0.05);
}

#[test]
fn persists_budget_exhausted_outcome_details() {
    let events = persisted_agent_fact_events();
    assert_eq!(
        events[2].payload["budget_exhausted"]["kind"],
        "llm_cost_usd"
    );
    assert_eq!(events[2].payload["budget_exhausted"]["cost_usd"], 1.25);
}

#[test]
fn persists_incomplete_outcome_details() {
    let events = persisted_agent_fact_events();
    assert_eq!(
        events[2].payload["incomplete_reason"],
        "inactivity_timeout_with_terminal_status"
    );
    assert_eq!(events[2].payload["outcome_kind"], "budget_exhausted");
    assert_eq!(events[2].payload["terminal_class"], "budget_exhausted");
    let payload = events[2].payload.to_string();
    assert!(payload.to_ascii_lowercase().contains("redacted"));
    assert!(!payload.contains("turn-secret"));
}

#[test]
fn persists_terminal_outcome_details() {
    let events = persisted_agent_fact_events();
    assert_eq!(events[2].payload["terminal_outcome"]["kind"], "policy_stop");
    assert_eq!(events[2].payload["terminal_outcome"]["reason"], "budget");
}

/// Credentials in the task text must not reach the canonical store in
/// cleartext. `conversation_store_tests.rs::redacts_text_before_persisting`
/// guarded this before the cutover; the canonical store applies only the
/// redaction policy its host installs, and `SqliteSessionStore::open`
/// installs `StoreHooks::default()`, whose `redaction` is `None`.
#[test]
fn redacts_task_text_before_persisting() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let artifacts = persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "sess-unsafe",
            parent_session_id: None,
            task: "Use FIREWORKS_API_KEY=fireworks-dotenv-secret",
            provider: "fixture",
            model: "fixture-fast",
            input_tokens: 1,
            output_tokens: 2,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts::default(),
    )
    .expect("headless persistence");

    let raw = std::fs::read(&artifacts.store_path).expect("read canonical store");
    let text = String::from_utf8_lossy(&raw);
    assert!(
        !text.contains("fireworks-dotenv-secret"),
        "canonical session store must not persist the raw credential"
    );
}

#[test]
fn persists_redacted_pipeline_diagnostics_as_canonical_custom_event() {
    use harn_session_store::ReadRange;

    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let fields = serde_json::json!({"api_key": "pipeline-secret-value"});
    persist_interactive_turn(
        &project,
        &ConversationMetadata {
            session_id: "sess-diagnostics",
            parent_session_id: None,
            task: "inspect diagnostics",
            provider: "fixture",
            model: "fixture-fast",
            input_tokens: 1,
            output_tokens: 2,
            pipeline_logs: &[ConversationPipelineLog {
                level: "warn",
                message: "Authorization: Bearer pipeline-secret-token",
                fields: Some(&fields),
            }],
            pipeline_logs_dropped: 3,
        },
        "tui",
    )
    .expect("persist diagnostics");

    let store =
        open_canonical_store(canonical_session_store_path(&project)).expect("open canonical store");
    let page = block_on(store.read(
        "sess-diagnostics",
        ReadRange {
            from_event_id: None,
            to_event_id: None,
            limit: None,
        },
    ))
    .expect("read diagnostics event");
    let event = page.events.last().expect("diagnostics event");
    assert_eq!(
        event.kind,
        SessionEventKind::Custom {
            custom_type: "burin.pipeline_diagnostics.v1".to_string(),
        }
    );
    assert_eq!(event.payload["pipeline_logs_dropped"], 3);
    let encoded = event.payload.to_string();
    assert!(!encoded.contains("pipeline-secret"));
    assert!(encoded.contains("[REDACTED]") || encoded.contains("[redacted]"));
}

/// The title assertion above only covers session *metadata*. Event payloads
/// take the other path — the store's redaction hook — so this proves the
/// hook is actually installed rather than silently absent.
#[test]
fn redacts_event_payloads_before_persisting() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    persist_interactive_session_open(
        &project,
        &InteractiveConversationSeed {
            session_id: "sess-events",
            parent_session_id: None,
            title: Some("safe title"),
            provider: "fixture",
            model: "fixture-fast",
            source: "tui",
        },
    )
    .expect("seed session");

    append_feedback_annotation(
        &project,
        "sess-events",
        serde_json::json!({
            "kind": "note",
            "text": "Authorization: Bearer provider-secret-key",
            "source": "user",
        }),
    )
    .expect("append feedback annotation");

    let database = canonical_session_store_path(&project);
    let raw = std::fs::read(&database).expect("read canonical store");
    let text = String::from_utf8_lossy(&raw);
    assert!(
        !text.contains("provider-secret-key"),
        "the store's redaction hook must strip credentials from event payloads"
    );
}

/// Ported from the deleted `conversation_store_tests.rs`. The self-test is
/// the product's own "can I persist here?" probe, so it needs to hold on a
/// writable root that has no store yet.
#[test]
fn persistence_selftest_passes_on_a_writable_root() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    conversation_persistence_selftest(&project).expect("selftest on a writable root");
    assert!(canonical_session_store_path(&project).is_file());
    assert!(crate::session_catalog::conversations_dir(&project).is_dir());
    assert_eq!(
        std::fs::read_dir(crate::session_catalog::conversations_dir(&project))
            .expect("feedback directory")
            .count(),
        0,
        "the write/readback probe must not become user feedback"
    );
    let store =
        open_canonical_store(canonical_session_store_path(&project)).expect("canonical store");
    assert!(block_on(store.list(Default::default()))
        .expect("list sessions")
        .is_empty());
}

#[test]
fn persistence_selftest_fails_loudly_when_burin_path_is_not_a_directory() {
    let root = tempfile::tempdir().expect("root");
    std::fs::write(root.path().join(".burin"), b"path collision").expect("collision file");
    let project = root.path().to_string_lossy().into_owned();

    let error = conversation_persistence_selftest(&project)
        .expect_err("a non-directory .burin path cannot persist sessions");
    assert!(!error.trim().is_empty());
    assert!(!canonical_session_store_path(&project).exists());
}

/// Ported from the deleted tests. The positive case (lineage persists) is
/// covered above; this is the negative branch, which nothing else asserts:
/// an unset parent must read back as `None`, not as an empty string.
#[test]
fn parent_session_id_absent_when_unset() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    persist_interactive_session_open(
        &project,
        &InteractiveConversationSeed {
            session_id: "sess-no-parent",
            parent_session_id: None,
            title: Some("no lineage"),
            provider: "fixture",
            model: "fixture-fast",
            source: "tui",
        },
    )
    .expect("seed session");

    assert_eq!(read_parent_session_id(&project, "sess-no-parent"), None);
}

/// Ported from the deleted tests. Seeding at session open must create the
/// row once; the first real turn updates that same session rather than
/// creating a second one.
#[test]
fn interactive_session_open_seeds_once_before_the_first_turn() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    persist_interactive_session_open(
        &project,
        &InteractiveConversationSeed {
            session_id: "sess-seeded",
            parent_session_id: None,
            title: None,
            provider: "openai",
            model: "gpt",
            source: "tui",
        },
    )
    .expect("seed session");

    let seeded = load_project_sessions(&project, 50).expect("catalog after seed");
    assert_eq!(seeded.entries.len(), 1);
    assert_eq!(seeded.entries[0].title.as_deref(), Some("New conversation"));

    persist_interactive_turn(
        &project,
        &ConversationMetadata {
            session_id: "sess-seeded",
            parent_session_id: None,
            task: "actually do the thing",
            provider: "openai",
            model: "gpt",
            input_tokens: 3,
            output_tokens: 4,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        "tui",
    )
    .expect("first turn");

    let after = load_project_sessions(&project, 50).expect("catalog after turn");
    assert_eq!(
        after.entries.len(),
        1,
        "the turn must not seed a second row"
    );
    assert_eq!(
        after.entries[0].title.as_deref(),
        Some("actually do the thing"),
        "the first turn titles the seeded session"
    );
}

/// The run record's status comes from an `agent_run_terminal` event, not from
/// the session being closed.
///
/// harn#8167 stopped projecting a closed session with no terminal as a
/// completed run, and it was right to: closing says only that somebody shut the
/// session. This is the writer's half of that contract. Reverting the terminal
/// append leaves the projection with nothing to read and every finished
/// headless run reports `unknown`.
#[test]
fn a_settled_turn_records_how_the_run_ended() {
    let events = persisted_run_terminal_events();
    assert_eq!(events.len(), 1, "exactly one terminal seals a run");
    let metadata = &events[0].payload["transcript_event"]["metadata"];
    // Harn reads the typed terminal first, so the loop's own classification
    // must survive the round trip verbatim.
    assert_eq!(metadata["terminal"]["kind"], "policy_stop");
    assert_eq!(metadata["terminal"]["reason"], "budget");
    assert_eq!(metadata["final_status"], "failed");
    assert_eq!(metadata["terminal_class"], "budget_exhausted");
    assert_eq!(
        metadata["stop_reason"],
        "inactivity_timeout_with_terminal_status"
    );
}

/// Direction control: a caller that observed no terminal writes none, so the
/// projection keeps saying `unknown` instead of being handed a manufactured
/// finish. Without this the fix could pass by stamping a terminal on every
/// persisted turn, which is the same defect pointing the other way.
#[test]
fn a_turn_that_reported_no_terminal_records_none() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "sess-silent",
            parent_session_id: None,
            task: "say nothing about the ending",
            provider: "fixture",
            model: "fixture-fast",
            input_tokens: 1,
            output_tokens: 1,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts::default(),
    )
    .expect("headless persistence");
    assert!(run_terminal_events(&project, "sess-silent").is_empty());
}

fn persisted_run_terminal_events() -> Vec<harn_session_store::StoredEvent> {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let terminal_outcome = serde_json::json!({"kind": "policy_stop", "reason": "budget"});
    persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "sess-terminal",
            parent_session_id: None,
            task: "record how the run ended",
            provider: "openai",
            model: "gpt-5.6",
            input_tokens: 1,
            output_tokens: 1,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts {
            incomplete_reason: Some("inactivity_timeout_with_terminal_status"),
            outcome_kind: Some("budget_exhausted"),
            terminal_class: Some("budget_exhausted"),
            terminal_outcome: Some(&terminal_outcome),
            run_final_status: Some("failed"),
            ..Default::default()
        },
    )
    .expect("persist canonical run terminal");
    run_terminal_events(&project, "sess-terminal")
}

fn run_terminal_events(project: &str, session_id: &str) -> Vec<harn_session_store::StoredEvent> {
    use harn_session_store::ReadRange;

    let store =
        open_canonical_store(canonical_session_store_path(project)).expect("open canonical store");
    block_on(store.read(session_id, ReadRange::default()))
        .expect("read canonical events")
        .events
        .into_iter()
        .filter(|event| event.kind.discriminator() == "agent_run_terminal")
        .collect()
}

/// The provider survives when the session already exists.
///
/// bc#8120. The headless persist used to win the create every time, because the
/// run was journaled into a session nothing else had opened. It no longer is:
/// the agent loop joins the session the host opened, so this upsert takes the
/// update arm. An update arm that cannot write what the create arm writes is a
/// silent field drop, and this one dropped the provider on every headless run.
///
/// The falsifier is the pre-existing session. Remove `attributes` from the
/// update arm and this fails while the create-arm coverage above still passes,
/// which is exactly how the defect reached main.
#[test]
fn the_provider_is_recorded_on_a_session_that_already_exists() {
    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    persist_interactive_session_open(
        &project,
        &InteractiveConversationSeed {
            session_id: "sess-already-open",
            parent_session_id: None,
            title: None,
            provider: "",
            model: "",
            source: "test",
        },
    )
    .expect("seed the session the host already opened");

    persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "sess-already-open",
            parent_session_id: None,
            task: "record the provider on an existing row",
            provider: "fixture",
            model: "fixture-fast-2026",
            input_tokens: 3,
            output_tokens: 4,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts::default(),
    )
    .expect("headless persistence");

    let catalog = load_project_sessions(&project, 50).expect("catalog");
    assert_eq!(catalog.entries.len(), 1, "the run must stay in one session");
    assert_eq!(catalog.entries[0].provider.as_deref(), Some("fixture"));
    assert_eq!(
        catalog.entries[0].model.as_deref(),
        Some("fixture-fast-2026")
    );
}

/// Persist one completed iteration whose ledger counts `provider_calls` calls,
/// and return how many `llm_call` evidence rows the host synthesized for it.
fn synthesized_llm_call_rows(provider_calls: u64) -> usize {
    use harn_session_store::ReadRange;

    let root = tempfile::tempdir().expect("root");
    let project = root.path().to_string_lossy().into_owned();
    let checkpoints = vec![UsageCheckpoint {
        totals: crate::usage_store::UsageTotals {
            input_tokens: 90,
            output_tokens: 10,
            ..Default::default()
        },
        provider: Some("openai".to_string()),
        model: Some("gpt-5.6".to_string()),
        llm_calls: 1,
        provider_calls,
        llm_call_attempts: 1,
        ..Default::default()
    }];
    persist_headless_conversation(
        &project,
        &ConversationMetadata {
            session_id: "sess-ledger-gap",
            parent_session_id: None,
            task: "count llm evidence",
            provider: "openai",
            model: "gpt-5.6",
            input_tokens: 90,
            output_tokens: 10,
            pipeline_logs: &[],
            pipeline_logs_dropped: 0,
        },
        &ConversationTurnFacts {
            stance_transitions: &[],
            skill_states: &[],
            incomplete_reason: None,
            end_reason: None,
            outcome_kind: None,
            terminal_class: None,
            error: None,
            budget_exhausted: None,
            terminal_outcome: None,
            run_final_status: None,
            completion_receipt: None,
            sandbox_policy: None,
            usage_checkpoints: &checkpoints,
            tool_call_events: &[],
        },
    )
    .expect("persist");
    let store =
        open_canonical_store(canonical_session_store_path(&project)).expect("open canonical store");
    block_on(store.read("sess-ledger-gap", ReadRange::default()))
        .expect("read canonical events")
        .events
        .into_iter()
        .filter(|event| {
            matches!(&event.kind, SessionEventKind::Custom { custom_type } if custom_type == "llm_call")
        })
        .count()
}

#[test]
fn a_call_made_before_the_loop_opened_is_not_synthesized_as_one_merged_row() {
    assert_eq!(
        synthesized_llm_call_rows(2),
        0,
        "Harn journals its own calls"
    );
    assert_eq!(synthesized_llm_call_rows(1), 1, "negative control");
}
