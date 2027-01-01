//! No test may start a `burin` that can open the developer's saved keys.
//!
//! The test binary itself is refused at run time. `burin` is the product, so a
//! test has to close the store for it: `test_env::burin_command` does.

use std::path::Path;

const EXECUTABLE: &str = "CARGO_BIN_EXE_burin";
const CONSTRUCTED: &str = "burin_command(env!(\"CARGO_BIN_EXE_burin\"))";
const CLOSED: &str = "\"BURIN_SKIP_KEYCHAIN\", \"1\"";
/// Keeps it from reading a key file outside the temporary folder.
const TEST_KEYS: &str = "\"BURIN_TEST_KEYS_ONLY\", \"1\"";

/// Tests that need the path itself, with how often and what for.
const OTHER_USES: &[(&str, usize, &str)] = &[
    ("common/mod.rs", 1, "names the program in a crash report"),
    (
        "control_socket/workers_pool.rs",
        1,
        "the worker pool starts it, and its launch hook closes the store",
    ),
    (
        "multicall_dispatch.rs",
        1,
        "passes the same path to burin_command and to a variable",
    ),
    (
        "offline_sample_terminal.rs",
        1,
        "starts it in a terminal with the store closed",
    ),
    (
        "release_install_layout.rs",
        2,
        "installs a copy, started with the store closed",
    ),
];

/// The one test of the open store: an empty home, no keyring, Linux only.
const OPEN_STORE: &str = "saved_key_storage.rs";

fn violations(file: &str, source: &str) -> Vec<String> {
    let mut found = Vec::new();
    let other = source.matches(EXECUTABLE).count() - source.matches(CONSTRUCTED).count();
    let listed = OTHER_USES.iter().find(|(name, _, _)| *name == file);
    if other != listed.map_or(0, |(_, count, _)| *count) {
        found.push(format!(
            "{file}: starts burin without burin_tui_util::test_env::burin_command"
        ));
    }
    // A cleared environment loses what the constructor set.
    let uses_burin = source.contains(EXECUTABLE);
    let cleared = source.matches(".env_clear()").count();
    if uses_burin
        && [CLOSED, TEST_KEYS]
            .iter()
            .any(|setting| cleared > source.matches(setting).count())
    {
        found.push(format!(
            "{file}: clears burin's environment without closing the store again"
        ));
    }
    let mut rest = source;
    while let Some(at) = rest.find("(\"BURIN_SKIP_KEYCHAIN\"") {
        rest = &rest[at + 1..];
        let removed = rest.starts_with("\"BURIN_SKIP_KEYCHAIN\")");
        if !rest.starts_with(CLOSED) && !(removed && file == OPEN_STORE) {
            found.push(format!("{file}: opens the saved keys for burin"));
        }
    }
    found
}

fn sources(root: &Path, directory: &Path, into: &mut Vec<(String, String)>) {
    for entry in std::fs::read_dir(directory).unwrap() {
        let path = entry.unwrap().path();
        if path.is_dir() {
            sources(root, &path, into);
        } else if path.extension().is_some_and(|extension| extension == "rs") {
            let name = path.strip_prefix(root).unwrap().to_string_lossy();
            into.push((
                name.replace('\\', "/"),
                std::fs::read_to_string(&path).unwrap(),
            ));
        }
    }
}

#[test]
fn every_burin_a_test_starts_has_its_saved_keys_closed() {
    let root = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests");
    let mut files = Vec::new();
    sources(&root, &root, &mut files);
    files.retain(|(name, _)| name != "burin_launch_audit.rs");
    let starts: usize = files
        .iter()
        .map(|(_, source)| source.matches(CONSTRUCTED).count())
        .sum();
    assert!(starts > 20, "found only {starts} tests that start burin");
    let found: Vec<_> = files
        .iter()
        .flat_map(|(name, source)| violations(name, source))
        .collect();
    assert!(found.is_empty(), "{}", found.join("\n"));
}

#[test]
fn the_audit_rejects_each_way_to_leave_the_store_open() {
    let raw = "Command::new(env!(\"CARGO_BIN_EXE_burin\"))";
    assert_eq!(violations("new.rs", raw).len(), 1);
    assert_eq!(violations("new.rs", CONSTRUCTED).len(), 0);
    let cleared = format!("{CONSTRUCTED}.env_clear()");
    assert_eq!(violations("new.rs", &cleared).len(), 1);
    let store_closed = format!("{cleared}.env({CLOSED})");
    assert_eq!(violations("new.rs", &store_closed).len(), 1);
    let closed_again = format!("{store_closed}.env({TEST_KEYS})");
    assert_eq!(violations("new.rs", &closed_again).len(), 0);
    for opened in [
        "(\"BURIN_SKIP_KEYCHAIN\", \"0\".to_string())",
        "(\"BURIN_SKIP_KEYCHAIN\", value)",
        ".env_remove(\"BURIN_SKIP_KEYCHAIN\")",
    ] {
        assert_eq!(violations("new.rs", opened).len(), 1, "{opened}");
    }
}
