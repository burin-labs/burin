//! Regressions for `/checkpoint revert`, whose applying form destroys
//! files and therefore has to be reached deliberately (#4285).

use super::super::actions::{settle_pending_checkpoint_submission, submit_prompt};
use super::slash_model::init_git_repo;
use super::*;
use burin_tui_engine::ChannelTransport;

fn confirmation_fixture() -> (tempfile::TempDir, App, ChannelTransport, String) {
    let repo = init_git_repo();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());
    let notice = run_command(&mut app, &transport, "/checkpoint create")
        .unwrap()
        .unwrap();
    let id = notice
        .split_whitespace()
        .nth(2)
        .unwrap()
        .trim_end_matches('.')
        .to_owned();
    (repo, app, transport, id)
}

#[test]
fn checkpoint_confirm_without_a_preview_cannot_delete_source() {
    let (repo, mut app, transport, id) = confirmation_fixture();
    let source = repo.path().join("new.txt");
    std::fs::write(&source, b"keep this file").unwrap();
    let ledger = repo.path().join(".burin/receipts/mutations.ndjson");
    let before = std::fs::read(&ledger).ok();
    let result = run_command(
        &mut app,
        &transport,
        &format!("/checkpoint revert {id} confirm"),
    );
    assert!(
        result.is_err(),
        "confirm applied without showing its change list first"
    );
    assert_eq!(std::fs::read(source).unwrap(), b"keep this file");
    assert_eq!(std::fs::read(ledger).ok(), before);
}

#[test]
fn checkpoint_confirm_extra_arguments_preview_without_mutating() {
    let (repo, mut app, transport, id) = confirmation_fixture();
    let source = repo.path().join("new.txt");
    std::fs::write(&source, b"keep this file").unwrap();
    let ledger = repo.path().join(".burin/receipts/mutations.ndjson");
    let before = std::fs::read(&ledger).ok();
    for suffix in ["confirm extra", "confirm confirm", "unknown"] {
        run_command(&mut app, &transport, &format!("/checkpoint revert {id}")).unwrap();
        let response = run_command(
            &mut app,
            &transport,
            &format!("/checkpoint revert {id} {suffix}"),
        )
        .unwrap()
        .unwrap();
        assert!(response.contains(&format!("/checkpoint revert {id} confirm")));
        assert_eq!(std::fs::read(&source).unwrap(), b"keep this file");
        assert_eq!(std::fs::read(&ledger).ok(), before);
        assert!(app.pending_checkpoint_revert.is_some());
    }
}

#[test]
fn checkpoint_confirm_cannot_apply_edits_made_after_its_preview() {
    let (repo, mut app, transport, id) = confirmation_fixture();
    let source = repo.path().join("new.txt");
    std::fs::write(&source, b"previewed bytes").unwrap();
    run_command(&mut app, &transport, &format!("/checkpoint revert {id}")).unwrap();
    std::fs::write(&source, b"later edits").unwrap();
    let later = repo.path().join("later.txt");
    std::fs::write(&later, b"never previewed").unwrap();
    let ledger = repo.path().join(".burin/receipts/mutations.ndjson");
    let before = std::fs::read(&ledger).ok();
    let result = run_command(
        &mut app,
        &transport,
        &format!("/checkpoint revert {id} confirm"),
    );
    assert!(result.is_err(), "confirm applied a recomputed change list");
    assert_eq!(std::fs::read(&source).unwrap(), b"later edits");
    assert_eq!(std::fs::read(&later).unwrap(), b"never previewed");
    assert_eq!(std::fs::read(&ledger).ok(), before);
    run_command(&mut app, &transport, &format!("/checkpoint revert {id}")).unwrap();
    let restored = run_command(
        &mut app,
        &transport,
        &format!("/checkpoint revert {id} confirm"),
    )
    .unwrap()
    .unwrap();
    assert!(restored.contains("Reverted to checkpoint"));
    assert!(!source.exists() && !later.exists());
    let rows: Vec<serde_json::Value> = std::fs::read_to_string(ledger)
        .unwrap()
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(
        rows.len(),
        1,
        "the interactive owner must record exactly once"
    );
    assert_eq!(rows[0]["artifacts"].as_array().unwrap().len(), 3);
}

#[test]
fn checkpoint_confirm_cannot_reuse_a_preview_for_another_target() {
    let (repo, mut app, transport, id) = confirmation_fixture();
    let source = repo.path().join("new.txt");
    std::fs::write(&source, b"retain this source").unwrap();
    let other =
        burin_tui_util::git_checkpoint::create_checkpoint(repo.path(), "other-target").unwrap();
    run_command(&mut app, &transport, &format!("/checkpoint revert {id}")).unwrap();
    assert!(run_command(
        &mut app,
        &transport,
        &format!("/checkpoint revert {} confirm", other.id)
    )
    .is_err());
    assert_eq!(std::fs::read(&source).unwrap(), b"retain this source");

    run_command(&mut app, &transport, &format!("/checkpoint revert {id}")).unwrap();
    let other_workspace = init_git_repo();
    app.project_root = other_workspace.path().to_string_lossy().into_owned();
    assert!(run_command(
        &mut app,
        &transport,
        &format!("/checkpoint revert {id} confirm")
    )
    .is_err());
    assert_eq!(std::fs::read(&source).unwrap(), b"retain this source");
    for root in [repo.path(), other_workspace.path()] {
        assert!(!root.join(".burin/receipts/mutations.ndjson").exists());
    }
}

/// The safety net runs on every prompt, so it has to be quiet. Announcing each
/// checkpoint would spend two lines of the user's transcript per turn to report
/// that nothing has gone wrong yet. The undo point still has to be reachable,
/// so the run's revert id goes to the review window — where someone inspecting
/// what the agent just did will look for it (#4285).
#[test]
fn the_automatic_checkpoint_records_its_id_without_announcing_itself() {
    let _guard = EnvGuard::new(&["BURIN_HOME"]);
    let home = crate::core::tests::canonical_tempdir().unwrap();
    std::env::set_var("BURIN_HOME", home.path());
    let repo = init_git_repo();
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());

    run_command(&mut app, &transport, "/checkpoint on").expect("enable checkpoint");
    app.composer.insert_str("edit the workspace");
    submit_prompt(&mut app, &transport).expect("submit prompt");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");
    req_rx.try_recv().expect("session prompt request");

    assert!(
        app.overlay_data.review.run_checkpoint_id().is_some(),
        "the turn has no undo point to offer"
    );
    let notice = app.notice_text().unwrap_or_default();
    assert!(
        !notice.to_lowercase().contains("checkpoint"),
        "the automatic checkpoint announced itself: {notice}"
    );
}

/// The applying form is one exact word. Anything else — a typo, a flag borrowed
/// from another tool, a bare "yes" — has to fall back to the preview, because a
/// near-miss on a destructive command must fail toward showing rather than
/// doing (#4285).
#[test]
fn only_the_exact_confirm_word_applies_a_revert() {
    let repo = init_git_repo();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());

    let notice = run_command(&mut app, &transport, "/checkpoint create")
        .expect("checkpoint create")
        .expect("notice");
    let checkpoint_id = notice
        .split_whitespace()
        .nth(2)
        .expect("checkpoint id")
        .trim_end_matches('.')
        .to_string();

    for near_miss in [
        "confrim", "--force", "-f", "yes", "y", "CONFIRM", "confirm!",
    ] {
        std::fs::write(repo.path().join("agent.txt"), "agent file\n").unwrap();
        let response = run_command(
            &mut app,
            &transport,
            &format!("/checkpoint revert {checkpoint_id} {near_miss}"),
        )
        .expect("checkpoint revert")
        .expect("notice");

        assert!(
            response.contains(&format!("/checkpoint revert {checkpoint_id} confirm")),
            "{near_miss:?} must preview and name the real confirm form: {response}"
        );
        assert!(
            repo.path().join("agent.txt").exists(),
            "{near_miss:?} applied a revert instead of previewing it"
        );
    }
}

/// Burin advertises the revert command at the moment the user does the safe
/// thing, so what it advertises has to be the previewing form.
#[test]
fn advertised_revert_commands_are_the_previewing_form() {
    let repo = init_git_repo();
    let (transport, _req_rx) = ChannelTransport::for_test();
    let mut app = App::new_with_project_root(repo.path().to_string_lossy().into_owned());

    let created = run_command(&mut app, &transport, "/checkpoint create")
        .expect("checkpoint create")
        .expect("notice");
    let listed = run_command(&mut app, &transport, "/checkpoint list")
        .expect("checkpoint list")
        .expect("notice");

    for advertisement in [&created, &listed] {
        assert!(
            advertisement.contains("/checkpoint revert "),
            "{advertisement}"
        );
        assert!(
            !advertisement.contains(" confirm"),
            "Burin must never hand the user a ready-to-run destructive command: {advertisement}"
        );
    }
}
