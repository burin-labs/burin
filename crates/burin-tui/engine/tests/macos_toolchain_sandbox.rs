#![cfg(target_os = "macos")]

use std::time::Duration;

use burin_tui_engine::{BudgetConfig, EngineConfig, BURIN_SANDBOX_CONFIG_ENV};
use burin_tui_host::BurinHostResponder;
use tokio::sync::Mutex;

#[allow(dead_code)]
mod common;

harn_hostlib::process_guardian_test_fixture!();

use common::{run_engine_probe_with_responder, EnvGuard};

static ENV_LOCK: Mutex<()> = Mutex::const_new(());
const HARN_ENV_VARS: [&str; 3] = [
    "HARN_PROJECT_ROOT",
    "HARN_STATE_DIR",
    BURIN_SANDBOX_CONFIG_ENV,
];

#[tokio::test(flavor = "multi_thread")]
async fn in_process_engine_writes_a_workspace_cargo_cache_without_widening_the_sandbox() {
    let _env = ENV_LOCK.lock().await;
    let env_guard = EnvGuard::new(&[
        "HARN_PROJECT_ROOT",
        "HARN_STATE_DIR",
        BURIN_SANDBOX_CONFIG_ENV,
        "CARGO_HOME",
    ]);
    let temp = tempfile::TempDir::new().expect("temp project");
    let outside = tempfile::TempDir::new().expect("outside control");
    let project_root = temp.path().to_string_lossy().into_owned();
    let cargo = temp.path().join(".burin/headless-cache/cargo-home");
    let advisory = cargo.join("advisory-dbs");
    let cache_write = advisory.join("db.lock");
    let outside_write = outside.path().join("denied");
    std::fs::create_dir_all(&advisory).expect("workspace cargo cache");
    let sandbox_config = temp.path().join("sandbox.json");
    std::fs::write(&sandbox_config, "{}").expect("write sandbox config");
    env_guard.set("HARN_PROJECT_ROOT", &project_root);
    env_guard.set("HARN_STATE_DIR", temp.path().join(".harn"));
    env_guard.set(BURIN_SANDBOX_CONFIG_ENV, &sandbox_config);
    env_guard.set("CARGO_HOME", &cargo);

    let pipeline = r#"
import { command_run } from "std/command"
fn main(harness: Harness) {
  const allowed = command_run(harness.tools, ["/bin/sh", "-c", "printf ok > \"$1\"", "probe", CACHE_WRITE], {timeout_ms: 10000})
  const denied = command_run(harness.tools, ["/bin/sh", "-c", "printf bad > \"$1\"", "probe", OUTSIDE_WRITE], {timeout_ms: 10000})
  const result = {profile: harness.system.sandbox_active_profile(), allowed: allowed, denied: denied}
  const text = json_stringify(result)
  harness.runtime.emit_response({text: text})
  return text
}
"#
    .replace(
        "CACHE_WRITE",
        &serde_json::to_string(&cache_write.to_string_lossy()).unwrap(),
    )
    .replace(
        "OUTSIDE_WRITE",
        &serde_json::to_string(&outside_write.to_string_lossy()).unwrap(),
    );
    let config = EngineConfig::from_process_with_budget(&project_root, BudgetConfig::default())
        .expect("native sandbox preflight")
        .without_provider_credentials();
    let (envelope, _) = run_engine_probe_with_responder(
        &project_root,
        &pipeline,
        "check workspace cargo cache",
        Duration::from_secs(60),
        config,
        &BurinHostResponder::new(&project_root),
        Some("code"),
    )
    .await;
    assert_eq!(
        envelope["profile"].as_str(),
        Some(burin_tui_engine::SandboxProfileChoice::default().effective_profile_name()),
        "the confined profile must be reached: {envelope}"
    );
    assert_eq!(envelope["allowed"]["exit_code"], 0, "{envelope}");
    assert_eq!(std::fs::read_to_string(&cache_write).unwrap(), "ok");
    assert!(
        envelope["denied"]["exit_code"]
            .as_i64()
            .is_some_and(|code| code != 0),
        "outside write must be refused: {envelope}"
    );
    assert!(
        envelope["denied"]["stderr"]
            .as_str()
            .unwrap_or("")
            .contains("Operation not permitted"),
        "outside write must reach the OS sandbox: {envelope}"
    );
    assert!(!outside_write.exists());
}

// command_run reaches the same confined spawn as the product's run tool.
// harness.process.run instead measures the ACP host capability manifest.
#[tokio::test(flavor = "multi_thread")]
async fn in_process_engine_can_run_swift_test_with_toolchain_sandbox() {
    assert!(
        std::path::Path::new("/usr/bin/swift").exists(),
        "native Swift toolchain is required"
    );

    let _env = ENV_LOCK.lock().await;
    let _env_guard = EnvGuard::new(&HARN_ENV_VARS);
    let temp = tempfile::TempDir::new().expect("temp project");
    let project_root = temp.path().to_string_lossy().into_owned();
    let state_dir = temp.path().join(".harn");
    let sandbox_config = temp.path().join("sandbox.json");
    std::fs::write(&sandbox_config, "{}").expect("write sandbox config");

    std::env::set_var("HARN_PROJECT_ROOT", &project_root);
    std::env::set_var("HARN_STATE_DIR", &state_dir);
    std::env::set_var(BURIN_SANDBOX_CONFIG_ENV, &sandbox_config);

    write_swift_package(temp.path());
    // Ask Darwin directly so an inherited private TMPDIR cannot move this
    // control away from the shared temp root a blanket grant would expose.
    let native_temp = std::process::Command::new("/usr/bin/getconf")
        .env_clear()
        .arg("DARWIN_USER_TEMP_DIR")
        .output()
        .expect("resolve native Darwin temporary root");
    assert!(
        native_temp.status.success(),
        "native temp lookup failed: {}",
        String::from_utf8_lossy(&native_temp.stderr)
    );
    let native_temp = std::path::PathBuf::from(
        String::from_utf8(native_temp.stdout)
            .expect("native temp path")
            .trim(),
    );
    assert!(native_temp.is_absolute() && native_temp.is_dir());
    let outside = tempfile::Builder::new()
        .prefix("burin-denied-temp-")
        .tempdir_in(&native_temp)
        .expect("sibling host temp probe");
    let denied_file = outside.path().join("outside.txt");
    let denied_write = outside.path().join("must-not-exist.txt");
    std::fs::write(&denied_file, "TOOLCHAIN-OUTSIDE-READ").expect("plant denied file");
    assert_eq!(
        std::fs::read_to_string(&denied_file).unwrap(),
        "TOOLCHAIN-OUTSIDE-READ"
    );

    let pipeline = r#"
import { command_run } from "std/command"
fn main(harness: Harness) {
  const baseline = command_run(harness.tools, ["/bin/sh", "-c", "printf PRIVATE-TEMP-BASELINE > \"$TMPDIR/baseline\" && cat \"$TMPDIR/baseline\" && printf '\\n%s' \"$TMPDIR\""], {timeout_ms: 10000})
  const result = command_run(harness.tools, ["/usr/bin/swift", "test", "--filter", "SysMonCoreTests"], {
    cwd: harness.env.get("HARN_PROJECT_ROOT") ?? "",
    timeout_ms: 120000,
  })
  const envelope = {
    profile: harness.system.sandbox_active_profile(),
    baseline: baseline,
    outside: command_run(harness.tools, ["/bin/cat", DENIED_PROBE], {timeout_ms: 10000}),
    outside_write: command_run(harness.tools, ["/bin/sh", "-c", "printf OUTSIDE-WRITE > \"$1\"", "denied-write", DENIED_WRITE], {timeout_ms: 10000}),
    exit_code: result?.exit_code ?? -1,
    status: result?.status ?? "",
    stdout: result?.stdout ?? "",
    stderr: result?.stderr ?? "",
  }
  const text = json_stringify(envelope)
  harness.runtime.emit_response({text: text})
  return text
}
"#;
    let pipeline = pipeline.replace(
        "DENIED_PROBE",
        &serde_json::to_string(&denied_file.to_string_lossy()).unwrap(),
    );
    let pipeline = pipeline.replace(
        "DENIED_WRITE",
        &serde_json::to_string(&denied_write.to_string_lossy()).unwrap(),
    );

    let config = EngineConfig::from_process_with_budget(&project_root, BudgetConfig::default())
        .expect("native sandbox preflight")
        .without_provider_credentials();
    let (envelope, _) = run_engine_probe_with_responder(
        &project_root,
        &pipeline,
        "resolve swift",
        Duration::from_secs(180),
        config,
        &BurinHostResponder::new(&project_root),
        Some("code"),
    )
    .await;
    assert_eq!(
        envelope["baseline"]["exit_code"], 0,
        "allowed baseline failed: {envelope}"
    );
    let baseline = envelope["baseline"]["stdout"]
        .as_str()
        .expect("baseline stdout");
    let private_temp = baseline
        .strip_prefix("PRIVATE-TEMP-BASELINE\n")
        .expect("baseline executed and reported TMPDIR");
    // Harn keeps a confined child's temp folder out of the repository, in a
    // per-workspace directory under the user cache.
    let sandbox_runtime_root = std::path::PathBuf::from(std::env::var("HOME").expect("HOME"))
        .join("Library/Caches/.harn-sandbox")
        .canonicalize()
        .expect("Harn sandbox runtime root");
    assert!(
        std::path::Path::new(private_temp)
            .canonicalize()
            .unwrap()
            .starts_with(&sandbox_runtime_root),
        "TMPDIR left Harn's sandbox runtime directory: {envelope}"
    );
    assert_eq!(
        envelope["profile"].as_str(),
        Some(burin_tui_engine::SandboxProfileChoice::default().effective_profile_name()),
        "sandbox was not reached: {envelope}",
    );
    assert!(
        envelope["outside_write"]["exit_code"]
            .as_i64()
            .is_some_and(|code| code != 0)
            && envelope["outside_write"]["stderr"]
                .as_str()
                .expect("write stderr")
                .contains("Operation not permitted"),
        "sibling host temp write was not denied by the OS: {envelope}"
    );
    assert!(
        !denied_write.exists(),
        "outside write landed despite its reported refusal"
    );
    assert_eq!(
        std::fs::read_to_string(&denied_file).unwrap(),
        "TOOLCHAIN-OUTSIDE-READ"
    );
    assert!(
        envelope["outside"]["exit_code"]
            .as_i64()
            .is_some_and(|code| code != 0),
        "outside read was not denied: {envelope}"
    );
    assert!(
        envelope["outside"]["stderr"]
            .as_str()
            .expect("outside stderr")
            .contains("Operation not permitted"),
        "outside refusal was not from the OS sandbox: {envelope}"
    );
    assert!(
        !envelope["outside"]["stdout"]
            .as_str()
            .expect("outside stdout")
            .contains("TOOLCHAIN-OUTSIDE-READ"),
        "outside contents leaked: {envelope}"
    );
    assert_eq!(envelope["exit_code"], 0, "swift test envelope: {envelope}");
    assert!(
        envelope["stdout"]
            .as_str()
            .expect("stdout")
            .contains("testSample]' passed")
            && envelope["stdout"]
                .as_str()
                .unwrap()
                .contains("Executed 1 test, with 0 failures"),
        "Swift case did not execute: {envelope}"
    );
    assert!(
        !envelope["stderr"]
            .as_str()
            .expect("stderr")
            .contains("file system sandbox blocked open"),
        "swift test envelope: {envelope}",
    );
}

fn write_swift_package(root: &std::path::Path) {
    std::fs::create_dir_all(root.join("Sources/SysMonCore")).expect("create source dir");
    std::fs::create_dir_all(root.join("Tests/SysMonCoreTests")).expect("create test dir");
    std::fs::write(
        root.join("Package.swift"),
        r#"// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "SysMonSmoke",
    products: [
        .library(name: "SysMonCore", targets: ["SysMonCore"]),
    ],
    targets: [
        .target(name: "SysMonCore"),
        .testTarget(name: "SysMonCoreTests", dependencies: ["SysMonCore"]),
    ]
)
"#,
    )
    .expect("write package manifest");
    std::fs::write(
        root.join("Sources/SysMonCore/Sample.swift"),
        r"public enum SysMonSmoke {
    public static func sample() -> Int {
        42
    }
}
",
    )
    .expect("write source");
    std::fs::write(
        root.join("Tests/SysMonCoreTests/SysMonCoreTests.swift"),
        r#"import Foundation
import XCTest
@testable import SysMonCore

final class SysMonCoreTests: XCTestCase {
    func testSample() {
        XCTAssertEqual(SysMonSmoke.sample(), 42)
        let expected = URL(fileURLWithPath: ProcessInfo.processInfo.environment["TMPDIR"]!)
            .resolvingSymlinksInPath().standardizedFileURL
        XCTAssertEqual(FileManager.default.temporaryDirectory.resolvingSymlinksInPath().standardizedFileURL, expected)
    }
}
"#,
    )
    .expect("write tests");
}
