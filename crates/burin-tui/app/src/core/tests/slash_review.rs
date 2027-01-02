//! `/review apply`: what it writes, what it refuses, and what it says.

use super::*;
use burin_tui_state::Overlay;

fn app_with_changes(paths: &[&str]) -> (tempfile::TempDir, App) {
    let dir = canonical_tempdir().unwrap();
    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".into());
    for path in paths {
        change_file(&app.host_session_controls, dir.path(), path, TWO_CHANGES);
    }
    app.show_changed_files();
    (dir, app)
}

#[test]
fn a_refused_file_stays_listed_while_the_others_are_taken_back() {
    let (dir, mut app) = app_with_changes(&["full.rs", "kept.rs", "part.rs", "touched.rs"]);
    let (transport, mut requests) = ChannelTransport::for_test();
    let read = |path: &str| std::fs::read_to_string(dir.path().join(path)).unwrap();
    std::fs::write(dir.path().join("touched.rs"), "the person's\n").unwrap();
    app.open_overlay(Overlay::Review);
    let store = &mut app.overlay_data.review.store;
    store.discard_file("full.rs");
    store.toggle_hunk("part.rs", 1);
    store.discard_file("touched.rs");

    let refusal = run_command(&mut app, &transport, "/review apply").expect_err("one refused");
    assert_eq!(
        refusal,
        "touched.rs has changed since. It was left alone. Taken back: full.rs, part.rs"
    );
    assert_eq!(read("full.rs"), TWO_CHANGES[0]);
    assert_eq!(read("part.rs"), TWO_CHANGES[1].replace('y', "x"));
    assert_eq!(read("kept.rs"), TWO_CHANGES[1]);
    assert_eq!(read("touched.rs"), "the person's\n");
    let review = &app.overlay_data.review;
    assert_eq!(review.focused_path(), Some("touched.rs"));
    assert_eq!(review.staged_file_count(), 1);
    assert!(review.has_pending_discards());
    assert_eq!(app.ui.overlay(), Overlay::Review);
    assert!(requests.try_recv().is_err(), "nothing is asked of Harn");
}

#[test]
fn staged_mode_also_tells_harn_which_writes_to_keep() {
    let (dir, mut app) = app_with_changes(&["full.rs", "kept.rs"]);
    let (transport, mut requests) = ChannelTransport::for_test();
    app.fs_apply_mode = FsApplyMode::Staged;
    app.open_overlay(Overlay::Review);
    app.overlay_data.review.store.discard_file("full.rs");

    let notice = run_command(&mut app, &transport, "/review apply")
        .expect("review apply")
        .expect("notice");
    assert_eq!(notice, "Taken back: full.rs");
    assert_eq!(
        std::fs::read_to_string(dir.path().join("full.rs")).unwrap(),
        TWO_CHANGES[0]
    );
    assert_eq!(app.overlay_data.review.staged_file_count(), 0);
    for (method, path) in [
        ("session/fs_commit_staged", "kept.rs"),
        ("session/fs_discard_staged", "full.rs"),
    ] {
        let request = requests.try_recv().expect("request");
        assert_eq!(request["method"], method);
        assert_eq!(request["params"]["paths"], json!([path]));
    }
}
