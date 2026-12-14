#![cfg(unix)]

mod support;

#[test]
fn public_private_writer_anchors_effects_across_parent_substitution() {
    support::run("private_writer_child");
}

#[test]
fn private_writer_child() {
    support::child(
        |path| {
            burin_tui_durable_file::replace_private(path, b"authorized replacement").map_err(
                |error| {
                    let phase = std::env::var("BURIN_PARENT_SWAP_PHASE").unwrap();
                    assert_eq!(
                        error.stage,
                        if phase == "cleanup" {
                            burin_tui_durable_file::Stage::WriteTemp
                        } else if phase == "before-publication" {
                            burin_tui_durable_file::Stage::Replace
                        } else {
                            burin_tui_durable_file::Stage::FlushDirectory
                        }
                    );
                    error.to_string()
                },
            )
        },
        true,
    );
}
