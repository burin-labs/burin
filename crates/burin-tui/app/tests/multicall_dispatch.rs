use std::process::{Command, Output};

use serde_json::Value;

fn inherited_harn_command() -> Command {
    let binary = env!("CARGO_BIN_EXE_burin");
    let mut command = burin_tui_util::test_env::burin_command(binary);
    command
        .env("BURIN_LINKED_HARN", binary)
        .env("BURIN_SKIP_KEYCHAIN", "1");
    command
}

fn json_output(output: Output) -> Value {
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
    serde_json::from_slice(&output.stdout).expect("real CLI JSON response")
}

#[test]
fn explicit_headless_child_ignores_the_inherited_harn_marker() {
    let output = inherited_harn_command()
        .args(["headless", "--print-json", "version"])
        .output()
        .expect("run physical Burin child");
    let version = json_output(output);
    assert!(version["linkedHarn"].is_object(), "{version}");
    assert!(version["gitSha"].is_string(), "{version}");
    assert!(
        version.get("data").is_none(),
        "Harn CLI answered: {version}"
    );
}

#[test]
fn explicit_acp_child_reaches_its_own_argument_parser() {
    let output = inherited_harn_command()
        .args(["acp-serve", "--no-such-option"])
        .output()
        .expect("run physical ACP child");
    assert!(!output.status.success());
    let error = String::from_utf8_lossy(&output.stderr);
    assert!(
        error.contains("burin acp-serve: unknown option --no-such-option"),
        "{error}"
    );
}

#[test]
fn harn_self_execution_keeps_its_inherited_dispatch() {
    let compiled_source = burin_tui_util::product_info::linked_harn().revision;
    assert!(
        matches!(compiled_source.len(), 40 | 64)
            && compiled_source
                .bytes()
                .all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte)),
        "compiled dependency metadata must contain the resolved Harn source"
    );
    let output = inherited_harn_command()
        .env("HARN_BUILD_REVISION", "0".repeat(40))
        .args(["version", "--json"])
        .output()
        .expect("run physical Harn child");
    let version = json_output(output);
    assert_eq!(version["ok"], true, "{version}");
    assert_eq!(version["data"]["name"], "harn-cli", "{version}");
    assert_eq!(
        version["data"]["source_revision"].as_str(),
        Some(compiled_source),
        "embedded Harn must report its compiled source despite a runtime override: {version}"
    );
    assert_eq!(
        version["data"]["runtime_content_fingerprint"]["source_revision"].as_str(),
        Some(compiled_source),
        "the embedded fingerprint must carry the same compiled source: {version}"
    );
    println!("embedded Harn build identity: {version}");
    assert!(
        version.get("linkedHarn").is_none(),
        "Burin answered: {version}"
    );
}

#[cfg(unix)]
#[test]
fn an_explicit_harn_alias_remains_authoritative() {
    use std::os::unix::process::CommandExt;

    let output = inherited_harn_command()
        .arg0("harn")
        .args(["headless", "--print-json", "version"])
        .output()
        .expect("run explicit Harn alias");
    assert!(!output.status.success());
    let error = String::from_utf8_lossy(&output.stderr);
    assert!(
        error.contains("unrecognized subcommand 'headless'"),
        "{error}"
    );
}
