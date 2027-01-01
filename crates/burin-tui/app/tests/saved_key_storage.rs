//! The `burin` program itself may use saved keys; a test binary may not.
//!
//! The open store is checked on Linux only: there it can be pointed at an empty
//! directory with no keyring in reach. macOS has one login Keychain, which no
//! test may open.

use std::process::Command;

fn listed_backend(command: &mut Command) -> String {
    let output = command
        .args(["headless", "keys", "list", "--json"])
        .output()
        .unwrap();
    let text = String::from_utf8_lossy(&output.stdout);
    let value: serde_json::Value = serde_json::from_str(text.trim()).unwrap_or_else(|error| {
        let errors = String::from_utf8_lossy(&output.stderr);
        panic!("{error}: {text}{errors}")
    });
    value["backend"]
        .as_str()
        .unwrap_or_else(|| panic!("{value}"))
        .to_string()
}

#[test]
fn burin_keeps_its_credential_store_closed_when_a_test_starts_it() {
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    assert_eq!(listed_backend(&mut command), "disabled");
}

#[cfg(target_os = "linux")]
#[test]
fn burin_opens_its_credential_store_wherever_cargo_built_it() {
    let home = tempfile::tempdir().unwrap();
    let mut command = burin_tui_util::test_env::burin_command(env!("CARGO_BIN_EXE_burin"));
    command
        .current_dir(home.path())
        .env_remove("BURIN_SKIP_KEYCHAIN")
        .env_remove("BURIN_CREDENTIAL_STORE_PATH")
        .env_remove("BURIN_CREDENTIAL_FILE_KEY")
        .env_remove("NEXTEST")
        .env("HOME", home.path())
        .env("XDG_CONFIG_HOME", home.path().join("config"))
        .env("XDG_RUNTIME_DIR", home.path())
        .env("BURIN_HOME", home.path().join("burin"))
        .env("DBUS_SESSION_BUS_ADDRESS", "unix:path=/nonexistent/bus");
    assert_eq!(listed_backend(&mut command), "file");
}
