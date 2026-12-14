use super::*;
use harn_session_store::{AppendEvent, CreateSession, SessionEventKind, SessionStore};
use serde_json::json;

fn projection(workspace: &std::path::Path, state: &std::path::Path) -> SessionRunRecordProjection {
    let launch = crate::PreparedEngineLaunch {
        project_root: workspace.to_path_buf(),
        launcher: harn_vm::security::LauncherEnvironment::from_snapshot(
            std::collections::BTreeMap::from([(
                "HARN_STATE_DIR".into(),
                state.to_string_lossy().into_owned(),
            )]),
        ),
        provider_credentials: None,
        github_login: None,
    };
    SessionRunRecordProjection::capture(&launch).unwrap()
}

fn write_session(
    database: &std::path::Path,
    workspace: &std::path::Path,
    id: &str,
    terminal: Option<(&str, &str)>,
) {
    let store = burin_tui_util::session_catalog::open_canonical_store(database).unwrap();
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    runtime.block_on(async {
        let workspace = workspace.to_string_lossy().into_owned();
        store.create(CreateSession {
            id: Some(id.into()),
            cwd: Some(workspace.clone()),
            project_scope: Some(workspace),
            ..CreateSession::default()
        }).await.unwrap();
        if let Some((status, kind)) = terminal {
            store.append(id, AppendEvent::new(
                SessionEventKind::Custom { custom_type: "agent_run_terminal".into() },
                json!({"transcript_event": {
                    "id": "terminal", "kind": "agent_run_terminal", "role": "assistant",
                    "text": "", "metadata": {
                        "final_status": status, "stop_reason": kind,
                        "terminal": {"kind": kind, "owner": if kind == "user_cancelled" {"user"} else {"agent"}, "reason": kind}
                    }
                }}),
            )).await.unwrap();
        }
    });
}

#[test]
fn captured_store_projects_actual_terminal_instead_of_default_launch_seed() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().canonicalize().unwrap();
    let state = workspace.join("selected-state");
    let projection = projection(&workspace, &state);
    for (id, status, kind, expected) in [
        ("stopped", "cancelled", "user_cancelled", "cancelled"),
        ("completed", "done", "natural", "completed"),
    ] {
        // Exact old address mismatch: the default store has a seed with the
        // same ID, while the selected writer has the actual terminal event.
        write_session(
            &workspace.join(".harn/session-store.sqlite"),
            &workspace,
            id,
            None,
        );
        write_session(
            &state.join("session-store.sqlite"),
            &workspace,
            id,
            Some((status, kind)),
        );
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let old = runtime
            .block_on(harn_vm::orchestration::materialize_session_run_record(
                &workspace, id, None,
            ))
            .unwrap();
        let old: serde_json::Value = serde_json::from_slice(&std::fs::read(old).unwrap()).unwrap();
        assert_eq!(old["status"], "unknown");
        let path = projection.project(id).unwrap().unwrap();
        let record: serde_json::Value =
            serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap();
        assert_eq!(record["status"], expected);
        assert_eq!(record["metadata"]["terminal"]["kind"], kind);
        assert_eq!(
            record["metadata"]["projected_from"]["session_event_count"],
            1
        );
        let linked = burin_tui_util::session_catalog::describe_project_session_at_store(
            &state.join("session-store.sqlite"),
            &workspace,
            id,
        )
        .unwrap()
        .unwrap();
        assert_eq!(linked.last_run_record_path.as_deref(), path.to_str());
        // The catalog also offers a guessed default-layout fallback. Inspect
        // the stored attribute so a removed link call cannot pass this check.
        let store = burin_tui_util::session_catalog::open_canonical_store(
            state.join("session-store.sqlite"),
        )
        .unwrap();
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let meta = runtime.block_on(store.describe(id)).unwrap();
        assert_eq!(
            meta.attributes
                .get(burin_tui_util::session_catalog::LAST_RUN_RECORD_PATH_ATTRIBUTE)
                .and_then(serde_json::Value::as_str),
            path.to_str()
        );
    }
}

#[test]
fn captured_default_store_projects_without_an_override() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().canonicalize().unwrap();
    let launch = crate::PreparedEngineLaunch {
        project_root: workspace.clone(),
        launcher: harn_vm::security::LauncherEnvironment::from_snapshot(Default::default()),
        provider_credentials: None,
        github_login: None,
    };
    let projection = SessionRunRecordProjection::capture(&launch).unwrap();
    write_session(
        &workspace.join(".harn/session-store.sqlite"),
        &workspace,
        "default",
        Some(("done", "natural")),
    );
    assert!(projection.project("default").unwrap().is_some());
}

#[test]
fn saved_session_report_is_generated_on_demand_and_refreshed_from_the_selected_store() {
    let env = burin_tui_util::test_env::EnvGuard::new(&["HARN_STATE_DIR", "HARN_RUN_DIR"]);
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().canonicalize().unwrap();
    let state = workspace.join("selected-state");
    env.set("HARN_STATE_DIR", state.to_str().unwrap());
    install_process_session_store_backend();
    write_session(
        &workspace.join(".harn/session-store.sqlite"),
        &workspace,
        "lazy-session",
        Some(("done", "natural")),
    );
    let database = state.join("session-store.sqlite");
    write_session(
        &database,
        &workspace,
        "lazy-session",
        Some(("cancelled", "user_cancelled")),
    );
    let load = || {
        burin_tui_util::session_catalog::describe_project_session_at_store(
            &database,
            &workspace,
            "lazy-session",
        )
        .unwrap()
        .unwrap()
    };
    let entry = load();
    assert_eq!(entry.message_count, Some(1));
    assert!(entry.last_run_record_path.is_none());
    // Interactive commands call this synchronous seam inside the UI runtime.
    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .unwrap();
    let path = runtime.block_on(async {
        burin_tui_util::session_catalog::require_project_run_record(
            workspace.to_str().unwrap(),
            &entry,
        )
        .unwrap()
    });
    let read =
        || -> serde_json::Value { serde_json::from_slice(&std::fs::read(&path).unwrap()).unwrap() };
    assert_eq!(read()["status"], "cancelled");
    let store = burin_tui_util::session_catalog::open_canonical_store(&database).unwrap();
    runtime.block_on(store.append(
        "lazy-session",
        AppendEvent::new(
            SessionEventKind::Custom {
                custom_type: "agent_run_terminal".into(),
            },
            json!({"transcript_event": {
            "id": "terminal-new", "kind": "agent_run_terminal", "role": "assistant", "text": "", "metadata": {
                    "final_status": "done", "stop_reason": "sentinel",
                    "terminal": {"kind": "natural", "owner": "agent", "reason": "sentinel"}
                }
            }}),
        ),
    ))
    .unwrap();
    assert_eq!(
        read()["status"],
        "cancelled",
        "the prior report is now stale"
    );
    let updated = load();
    assert_eq!(updated.message_count, Some(2));
    assert_eq!(
        burin_tui_util::session_catalog::require_project_run_record(
            workspace.to_str().unwrap(),
            &updated,
        )
        .unwrap(),
        path
    );
    assert_eq!(read()["status"], "completed");
}

#[test]
fn captured_shared_store_refuses_foreign_and_missing_rows_without_linking() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().canonicalize().unwrap();
    let foreign = tempfile::tempdir().unwrap();
    let foreign = foreign.path().canonicalize().unwrap();
    let state = workspace.join("shared-state");
    let projection = projection(&workspace, &state);
    write_session(
        &state.join("session-store.sqlite"),
        &foreign,
        "foreign",
        Some(("done", "natural")),
    );
    assert!(projection.project("foreign").is_err());
    assert!(projection.project("missing").unwrap().is_none());
    let row = burin_tui_util::session_catalog::describe_project_session_at_store(
        &state.join("session-store.sqlite"),
        &foreign,
        "foreign",
    )
    .unwrap()
    .unwrap();
    assert!(row.last_run_record_path.is_none());
    assert!(!workspace.join(".harn-runs/foreign.json").exists());
    assert!(!state.join(".harn-runs/foreign.json").exists());
}

#[test]
fn captured_unused_seed_is_discarded_without_exporting_a_run() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().canonicalize().unwrap();
    let state = workspace.join("selected-state");
    write_session(
        &state.join("session-store.sqlite"),
        &workspace,
        "unused",
        None,
    );
    assert!(projection(&workspace, &state)
        .project("unused")
        .unwrap()
        .is_none());
    assert!(
        burin_tui_util::session_catalog::describe_project_session_at_store(
            &state.join("session-store.sqlite"),
            &workspace,
            "unused"
        )
        .unwrap()
        .is_none()
    );
}

#[test]
fn captured_store_refuses_malformed_database_without_a_default_fallback() {
    let root = tempfile::tempdir().unwrap();
    let workspace = root.path().canonicalize().unwrap();
    let state = workspace.join("selected-state");
    std::fs::create_dir(&state).unwrap();
    std::fs::write(state.join("session-store.sqlite"), b"not a sqlite database").unwrap();
    write_session(
        &workspace.join(".harn/session-store.sqlite"),
        &workspace,
        "default-only",
        Some(("done", "natural")),
    );
    assert!(projection(&workspace, &state)
        .project("default-only")
        .is_err());
    assert!(!workspace.join(".harn-runs/default-only.json").exists());
}
