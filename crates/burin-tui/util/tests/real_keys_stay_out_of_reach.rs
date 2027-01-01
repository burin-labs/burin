//! A key file where a person keeps one is invisible to a test program.
//!
//! One test, because it changes this process's environment and, at the end,
//! what the process is.

use burin_tui_util::process_identity::declare_burin_process;
use burin_tui_util::provider_env::dotenv_value_for_names;
use burin_tui_util::workspace_trust::declare_trusted_for_run;
use std::path::Path;

const NAME: &str = "BURIN_TEST_PLANTED_KEY";

fn plant(folder: &Path) {
    std::fs::create_dir_all(folder).unwrap();
    std::fs::write(folder.join(".env"), format!("{NAME}=made-up\n")).unwrap();
}

/// A project's own keys count only in a trusted folder, so trust it: otherwise
/// a check that finds no key would pass without having looked.
fn plant_in_trusted(project: &Path) {
    plant(project);
    declare_trusted_for_run(project.to_str().unwrap());
}

fn finds_a_key(project: &Path) -> bool {
    dotenv_value_for_names(project.to_str().unwrap(), &[NAME.to_string()]).is_some()
}

#[test]
fn a_test_finds_no_key_outside_the_temporary_folder() {
    let outside = tempfile::tempdir_in(env!("CARGO_TARGET_TMPDIR")).unwrap();
    let temporary = std::env::temp_dir().canonicalize().unwrap();
    assert!(!outside
        .path()
        .canonicalize()
        .unwrap()
        .starts_with(temporary));
    let (home, project) = (outside.path().join("home"), outside.path().join("project"));
    plant(&home.join(".burin"));
    plant_in_trusted(&project);
    let empty = tempfile::tempdir().unwrap();
    for name in [
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_EVAL_DOTENV_PATH",
        "HARN_PROJECT_ROOT",
        "BURIN_TEST_KEYS_ONLY",
        "NEXTEST",
        NAME,
    ] {
        std::env::remove_var(name);
    }

    std::env::set_var("HOME", &home);
    assert!(!finds_a_key(empty.path()), "found the key in the home");
    std::env::set_var("HOME", empty.path());
    assert!(!finds_a_key(&project), "found the key in the project");
    std::env::set_var("BURIN_EVAL_ENV_FILE", project.join(".env"));
    assert!(
        !finds_a_key(empty.path()),
        "found the key by its named path"
    );
    std::env::remove_var("BURIN_EVAL_ENV_FILE");

    // A test that wants a key writes a made-up one in the temporary folder.
    let made_up = tempfile::tempdir().unwrap();
    plant_in_trusted(made_up.path());
    assert!(finds_a_key(made_up.path()));

    // Burin itself finds the same files, so the checks above did look there.
    declare_burin_process();
    assert!(finds_a_key(&project));
    std::env::set_var("HOME", &home);
    assert!(finds_a_key(empty.path()));
}
