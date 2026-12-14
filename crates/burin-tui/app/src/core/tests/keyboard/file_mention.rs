use super::*;

// ---- @ file mention picker ----------------------------------------------

#[test]
fn file_mention_menu_accepts_file_and_submits_resource_block() {
    let (transport, mut req_rx) = ChannelTransport::for_test();
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let src = dir.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    // An ignored build tree sorts first and must not be offered; a file
    // created after the first `@` must be.
    std::fs::write(dir.path().join(".gitignore"), "build/\n").unwrap();
    std::fs::create_dir_all(dir.path().join("build")).unwrap();
    std::fs::write(dir.path().join("build/main.rs"), "generated\n").unwrap();

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    app.session_id = Some("sess-1".to_string());
    apply_action(&mut app, &transport, Action::Insert('@')).expect("open picker");
    apply_action(
        &mut app,
        &transport,
        Action::Edit(crate::core::actions::EditOp::Backspace),
    )
    .expect("close picker");
    std::fs::write(src.join("main.rs"), "fn main() {}\n").unwrap();
    for ch in "read @main".chars() {
        apply_action(&mut app, &transport, Action::Insert(ch)).expect("type");
    }

    let menu = app.composer_menu.as_ref().expect("file menu");
    assert_eq!(menu.kind, ComposerMenuKind::FileMention);
    assert_eq!(
        menu.picker.selected().expect("selected").label,
        "src/main.rs"
    );

    apply_action(&mut app, &transport, Action::ComposerMenuConfirm).expect("accept");
    assert_eq!(app.composer.text(), "read [ src/main.rs ] ");
    assert_eq!(app.composer.file_mentions().len(), 1);

    #[cfg(unix)]
    edit_composer_externally(&mut app, &transport);

    apply_action(&mut app, &transport, Action::Submit).expect("submit");
    settle_pending_checkpoint_submission(&mut app, &transport).expect("checkpoint settles");
    let frame = req_rx.try_recv().expect("prompt request");
    let prompt = frame["params"]["prompt"].as_array().expect("prompt blocks");
    assert_eq!(prompt.len(), 2);
    assert_eq!(prompt[1]["type"], json!("resource"));
    assert!(prompt[1]["resource"]["uri"].is_string());
    assert_eq!(prompt[1]["resource"]["text"], json!("fn main() {}\n"));
}

#[cfg(unix)]
#[test]
fn file_mention_picker_skips_symlinks() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let outside = crate::core::tests::canonical_tempdir().unwrap();
    let outside_file = outside.path().join("secret.txt");
    std::fs::write(&outside_file, "secret\n").unwrap();
    std::os::unix::fs::symlink(&outside_file, dir.path().join("leak.txt")).unwrap();

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    for ch in "read @leak".chars() {
        apply_action(&mut app, &transport, Action::Insert(ch)).expect("type");
    }

    let menu = app.composer_menu.as_ref().expect("file menu");
    assert_eq!(menu.kind, ComposerMenuKind::FileMention);
    assert!(
        menu.picker.selected().is_none(),
        "symlinked files should not be attachable through the picker"
    );
}

#[test]
fn file_mention_picker_handles_unusual_file_names() {
    let (transport, _req_rx) = ChannelTransport::for_test();
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    let src = dir.path().join("src");
    std::fs::create_dir_all(&src).unwrap();
    std::fs::write(src.join("odd\tname.rs"), "mod x;\n").unwrap();

    let mut app = App::new_with_project_root(dir.path().to_string_lossy().into_owned());
    for ch in "read @odd".chars() {
        apply_action(&mut app, &transport, Action::Insert(ch)).expect("type");
    }

    apply_action(&mut app, &transport, Action::ComposerMenuConfirm).expect("accept");
    assert_eq!(app.composer.text(), "read [ src/odd\tname.rs ] ");
}
