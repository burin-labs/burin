//! A `burin` installed into a prefix must find the pipelines shipped with it.
//!
//! This is the #6410 regression. There were three hand-rolled pipeline
//! resolvers; the two serving `burin headless` looked only at
//! `BURIN_PIPELINE_DIR`, a walk up from the project root, and
//! `~/.burin/pipelines`, never beside the executable. So an installed `burin`
//! answered `--version` and every harn-delegated subcommand failed with
//! "Burin pipeline directory not found. Set BURIN_PIPELINE_DIR or run from the
//! burin-code repo" — advice an installed user cannot act on.
//!
//! The shape matters as much as the fix: `--version` passing is why this
//! survived. A smoke test that stops there reports a healthy install. So this
//! test runs a real subcommand, from a real prefix layout, outside any
//! checkout, with a clean environment.

mod common;

use std::path::{Path, PathBuf};
use std::process::Command;

use common::{
    completion_judge_done_mock, mock_header, with_hermetic_burin_home, with_hermetic_harn_roots,
    write_provider_catalog_with_tool_support,
};

/// Build `<prefix>/bin/burin` + `<prefix>/share/burin/pipelines`, the layout a
/// package manager produces.
///
/// The binary is **hard-linked**, not copied or symlinked. A copy would move
/// hundreds of megabytes per run, and a symlink would defeat the test:
/// `current_exe` canonicalizes, so resolution would anchor back at
/// `target/debug` and find the checkout instead of the prefix.
fn install_into_prefix(prefix: &Path) -> PathBuf {
    let bin_dir = prefix.join("bin");
    std::fs::create_dir_all(&bin_dir).expect("create bin dir");
    let installed = bin_dir.join("burin");
    stage_binary(&installed);

    let pipelines = prefix.join("share/burin/pipelines");
    let source = repo_pipelines();
    copy_tree(&source, &pipelines);
    assert!(
        pipelines.join("mode/auto.harn").is_file(),
        "the staged prefix must carry mode/auto.harn",
    );
    installed
}

/// Put the built `burin` binary at `installed`, preferring a hard link.
///
/// The hard link is the fast path and stays the default, but it only works
/// within one filesystem. `TempDir` follows `TMPDIR`, and on some CI runners
/// that is a different device from the Cargo target directory (Blacksmith's
/// hosted Linux images are the fleet's case), where `link()` fails with
/// `EXDEV`. That is a property of the runner's mounts, not of the install
/// layout under test, so fall back to a copy rather than failing the suite.
///
/// A copy is still faithful — a real package manager copies too — it is only
/// slower, which is why it is the fallback and not the default. A symlink
/// remains unusable in either case: `current_exe` canonicalizes, so resolution
/// would anchor back at `target/debug` and find the checkout, not the prefix.
fn stage_binary(installed: &Path) {
    let built = Path::new(env!("CARGO_BIN_EXE_burin"));
    match std::fs::hard_link(built, installed) {
        Ok(()) => {}
        Err(error) if error.kind() == std::io::ErrorKind::CrossesDevices => {
            std::fs::copy(built, installed).expect(
                "copy the burin binary into the prefix after a cross-device hard link failure",
            );
        }
        Err(error) => panic!("hard-link the burin binary into the prefix: {error:?}"),
    }
}

fn repo_pipelines() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR"))
        .ancestors()
        .find_map(|dir| {
            let candidate = dir.join("Sources/BurinCore/Resources/pipelines");
            candidate
                .join("mode/auto.harn")
                .is_file()
                .then_some(candidate)
        })
        .expect("the checkout's pipelines tree")
}

fn copy_tree(from: &Path, to: &Path) {
    std::fs::create_dir_all(to).expect("create dest dir");
    for entry in std::fs::read_dir(from).expect("read source dir") {
        let entry = entry.expect("dir entry");
        let target = to.join(entry.file_name());
        if entry.file_type().expect("file type").is_dir() {
            copy_tree(&entry.path(), &target);
        } else {
            std::fs::copy(entry.path(), &target).expect("copy file");
        }
    }
}

/// The release projection includes a Harn manifest, lock, and installed
/// generation beside the pipelines. Unlike the older location-only fixture,
/// this one exercises Harn's package loader and run-record writer.
fn install_runtime_package(prefix: &Path) -> PathBuf {
    let source = repo_pipelines().parent().unwrap().to_path_buf();
    let package = prefix.join("lib/burin");
    std::fs::create_dir_all(&package).unwrap();
    std::fs::copy(source.join("harn-runtime.toml"), package.join("harn.toml")).unwrap();
    std::fs::copy(
        source.join("harn-static-check-capabilities.json"),
        package.join("harn-static-check-capabilities.json"),
    )
    .unwrap();
    std::fs::copy(
        source.join("harn-package-state/project/harn.lock"),
        package.join("harn.lock"),
    )
    .unwrap();
    copy_tree(
        &source.join("harn-package-state/state"),
        &package.join(".harn"),
    );
    copy_tree(&source.join("pipelines"), &package.join("pipelines"));
    let installed = package.join("burin");
    stage_binary(&installed);
    installed
}

#[cfg(unix)]
fn set_tree_readonly(root: &Path, readonly: bool) {
    use std::os::unix::fs::PermissionsExt;
    for entry in std::fs::read_dir(root).unwrap() {
        let entry = entry.unwrap();
        if entry.file_type().unwrap().is_dir() {
            set_tree_readonly(&entry.path(), readonly);
        } else {
            // The installed executable is a hard link to Cargo's output. Its
            // containing prefix is read-only; changing this inode's mode
            // would also change the compiler artifact shared by this test.
            if entry.file_name() == "burin" {
                continue;
            }
            let mut mode = entry.metadata().unwrap().permissions();
            if readonly {
                mode.set_readonly(true);
            } else {
                mode.set_mode(mode.mode() | 0o200);
            }
            std::fs::set_permissions(entry.path(), mode).unwrap();
        }
    }
    let mut mode = std::fs::metadata(root).unwrap().permissions();
    if readonly {
        mode.set_readonly(true);
    } else {
        mode.set_mode(mode.mode() | 0o200);
    }
    std::fs::set_permissions(root, mode).unwrap();
}

fn assert_no_bytes_in_tree(root: &Path, needle: &[u8]) {
    for entry in std::fs::read_dir(root).unwrap() {
        let entry = entry.unwrap();
        if entry.file_type().unwrap().is_dir() {
            assert_no_bytes_in_tree(&entry.path(), needle);
        } else if entry.file_type().unwrap().is_file() {
            let bytes = std::fs::read(entry.path()).unwrap();
            assert!(
                !bytes.windows(needle.len()).any(|window| window == needle),
                "synthetic credential leaked into {}",
                entry.path().display()
            );
        }
    }
}

#[cfg(unix)]
#[test]
fn installed_runtime_runs_from_a_readonly_prefix_for_two_user_homes() {
    let prefix = tempfile::TempDir::new().unwrap();
    let installed = install_runtime_package(prefix.path());
    let package = installed.parent().unwrap();
    assert_readonly_runtime_for_two_user_homes(&installed, package);
}

#[cfg(unix)]
#[test]
fn installed_app_snapshot_runs_native_package_imports_for_two_user_homes() {
    let prefix = tempfile::TempDir::new().unwrap();
    let contents = prefix.path().join("Burin Code.app/Contents");
    let resources = contents.join("Resources/burin_BurinCore.bundle/Contents/Resources");
    let source = repo_pipelines().parent().unwrap().to_path_buf();
    std::fs::create_dir_all(&resources).unwrap();
    for name in [
        "harn-runtime.toml",
        "harn-static-check-capabilities.json",
        "providers.toml",
    ] {
        std::fs::copy(source.join(name), resources.join(name)).unwrap();
    }
    for name in ["harn-package-state", "pipelines"] {
        copy_tree(&source.join(name), &resources.join(name));
    }
    let installed = contents.join("Helpers/burin-cli");
    std::fs::create_dir_all(installed.parent().unwrap()).unwrap();
    // The read-only tree includes this executable, so copy it rather than
    // changing the permissions of Cargo's output through a hard link.
    std::fs::copy(env!("CARGO_BIN_EXE_burin"), &installed).unwrap();
    assert_readonly_runtime_for_two_user_homes(&installed, &contents);
    assert!(!resources.join("harn.toml").exists());
    assert!(!resources.join(".harn").exists());
}

#[cfg(unix)]
fn assert_readonly_runtime_for_two_user_homes(installed: &Path, package: &Path) {
    const SYNTHETIC_SECRET: &str = "sk-test-readonly-prefix-sentinel-6424";
    set_tree_readonly(package, true);

    let first = tempfile::TempDir::new().unwrap();
    let mut status = Command::new(installed);
    status
        .args(["headless", "--print-json", "--project"])
        .arg(first.path())
        .arg("status")
        .env(
            "BURIN_HARN_BINARY",
            repo_pipelines().parent().unwrap().join("bin/harn"),
        )
        .env("OPENAI_API_KEY", SYNTHETIC_SECRET)
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_TEST_KEYS_ONLY", "1");
    with_hermetic_burin_home(&mut status, first.path());
    with_hermetic_harn_roots(&mut status, first.path());
    let status_output = status.output().unwrap();
    let status_value: serde_json::Value = serde_json::from_slice(&status_output.stdout).unwrap();
    assert_eq!(
        status_value["exit_code"],
        0,
        "installed status failed: {}",
        String::from_utf8_lossy(&status_output.stdout)
    );

    let second = tempfile::TempDir::new().unwrap();
    let catalog = write_provider_catalog_with_tool_support(
        second.path(),
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = second.path().join("llm-mock.jsonl");
    std::fs::write(
        &mock,
        format!(
            "{}\n{}\n{}\n{}\n",
            mock_header(),
            serde_json::json!({"id":"auxiliary","scope":"default","consume":"sticky","match":"*","text":"generic"}),
            serde_json::json!({"id":"done","scope":"agent.main","consume":"sticky","match":"*","text":"Done.\n\n<done>##DONE##</done>"}),
            completion_judge_done_mock("The greeting was returned.")
        ),
    )
    .unwrap();
    let mut agent = Command::new(installed);
    agent
        .args(["headless", "--print-json", "--project"])
        .arg(second.path())
        .args([
            "agent",
            "--model",
            "fixture-fast",
            "--approve",
            "auto",
            "--no-web",
            "--timeout",
            "180",
            "--inactivity-timeout",
            "60",
            "--llm-mock",
        ])
        .arg(&mock)
        .args(["--task", "Say hello."])
        .env("BURIN_PROVIDER_CATALOG", catalog)
        .env("OPENAI_API_KEY", SYNTHETIC_SECRET)
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_TEST_KEYS_ONLY", "1");
    with_hermetic_burin_home(&mut agent, second.path());
    with_hermetic_harn_roots(&mut agent, second.path());
    let turn = agent.output().unwrap();
    let value: serde_json::Value = serde_json::from_slice(&turn.stdout).unwrap_or_else(|error| {
        panic!(
            "installed turn produced no JSON ({error}): {}",
            String::from_utf8_lossy(&turn.stderr)
        )
    });
    assert!(
        value["usage"]["llm_call_attempts"].as_u64().unwrap_or(0) > 0,
        "installed turn did not reach the model: {value}"
    );
    assert!(
        value["assistant_text"]
            .as_str()
            .is_some_and(|text| text.contains("Done.")),
        "installed turn did not finish: {value}"
    );
    assert_eq!(
        value["completed"], true,
        "installed turn did not complete: {value}"
    );
    assert!(
        turn.status.success(),
        "completed turn must exit successfully"
    );
    if installed
        .file_name()
        .is_some_and(|name| name == "burin-cli")
    {
        let provenance = &value["pipeline_root"];
        let projection = &provenance["runtime_package"];
        assert_eq!(projection["executed_root"], provenance["root"]);
        assert!(projection["source_root"].as_str().unwrap().contains(
            "Burin Code.app/Contents/Resources/burin_BurinCore.bundle/Contents/Resources/pipelines"
        ));
        assert_ne!(projection["source_root"], projection["executed_root"]);
    }
    let run_record = value["conversation_artifacts"]["run_record"]
        .as_str()
        .expect("agent recorded its run");
    assert!(
        Path::new(run_record).is_file(),
        "run record was not persisted"
    );
    for output in [
        &status_output.stdout,
        &status_output.stderr,
        &turn.stdout,
        &turn.stderr,
    ] {
        assert!(
            !output
                .windows(SYNTHETIC_SECRET.len())
                .any(|window| window == SYNTHETIC_SECRET.as_bytes()),
            "synthetic credential leaked into CLI output"
        );
    }
    assert_no_bytes_in_tree(first.path(), SYNTHETIC_SECRET.as_bytes());
    assert_no_bytes_in_tree(second.path(), SYNTHETIC_SECRET.as_bytes());
    assert!(!package.join(".harn/package-install.lock").exists());
    assert!(!package.join(".harn-runs").exists());
    set_tree_readonly(package, false);
}

/// A headless subcommand run the way an installed user runs it: from a
/// directory that is not a burin-code checkout, with no `BURIN_PIPELINE_DIR`
/// and no `~/.burin/pipelines` to fall back to.
#[test]
fn an_installed_burin_resolves_the_pipelines_shipped_beside_it() {
    let prefix = tempfile::TempDir::new().expect("prefix");
    let installed = install_into_prefix(prefix.path());

    let project = tempfile::TempDir::new().expect("project");
    let mut cmd = Command::new(&installed);
    cmd.arg("headless")
        .arg("--project")
        .arg(project.path())
        .arg("diagnose")
        .current_dir(project.path())
        .env_remove("BURIN_PIPELINE_DIR")
        .env_remove("BURIN_PIPELINE")
        .env("BURIN_SKIP_KEYCHAIN", "1")
        .env("BURIN_TEST_KEYS_ONLY", "1");
    with_hermetic_burin_home(&mut cmd, project.path());
    with_hermetic_harn_roots(&mut cmd, project.path());

    let output = cmd.output().expect("run the installed burin");
    let combined = format!(
        "{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr),
    );

    assert!(
        !combined.contains("pipeline directory not found"),
        "an installed burin failed to find its own pipelines:\n{combined}",
    );
}

/// The half that always worked, kept beside the half that did not, because
/// their disagreement is the defect. If this passes and the test above fails,
/// the install is broken in exactly the way that looked healthy.
#[test]
fn version_alone_is_not_evidence_that_an_install_works() {
    let prefix = tempfile::TempDir::new().expect("prefix");
    let bin_dir = prefix.path().join("bin");
    std::fs::create_dir_all(&bin_dir).expect("create bin dir");
    let installed = bin_dir.join("burin");
    stage_binary(&installed);

    let project = tempfile::TempDir::new().expect("project");
    let mut cmd = Command::new(&installed);
    cmd.arg("--version")
        .current_dir(project.path())
        .env_remove("BURIN_PIPELINE_DIR")
        .env_remove("BURIN_PIPELINE");
    with_hermetic_burin_home(&mut cmd, project.path());

    let output = cmd.output().expect("run --version");
    assert!(
        output.status.success(),
        "--version answers even with no pipelines installed at all, which is \
         why it cannot stand in for a working install",
    );
}

#[cfg(unix)]
mod installed_update {
    use super::*;
    use std::os::unix::fs::PermissionsExt;
    use std::process::Output;

    fn invoke_update(binary: &Path, directory: &Path) -> Output {
        Command::new(binary)
            .arg("update")
            .current_dir(directory)
            .env_clear()
            .env("HOME", directory)
            .env("PATH", "/usr/bin:/bin")
            .output()
            .expect("run the installed burin executable")
    }

    #[test]
    fn downloaded_install_names_the_release_page_without_claiming_success() {
        let root = tempfile::tempdir().unwrap();
        let bin = install_runtime_package(&root.path().join(".local"));

        let result = invoke_update(&bin, root.path());
        assert_eq!(result.status.code(), Some(1));
        assert!(result.stdout.is_empty());
        let error = String::from_utf8(result.stderr).unwrap();
        assert!(error.contains("No update was installed."), "{error}");
        assert!(
            error.contains("https://github.com/burin-labs/burin-releases/releases"),
            "{error}"
        );
        assert!(
            error.contains("extract the archive for your platform"),
            "{error}"
        );
        assert!(error.contains("get the latest release"), "{error}");
        assert!(
            error.contains("replace the complete installed package"),
            "{error}"
        );
        assert!(error.contains("same package manager"), "{error}");
        assert!(!root.path().join(".git").exists());
    }

    #[test]
    fn source_install_still_runs_its_own_updater_outside_the_checkout() {
        let root = tempfile::tempdir().unwrap();
        let checkout = root.path().join("checkout");
        let bin = checkout.join("target/debug/burin");
        let updater = checkout.join("scripts/update-global-burin.sh");
        let outside = root.path().join("outside");
        std::fs::create_dir_all(bin.parent().unwrap()).unwrap();
        std::fs::create_dir_all(updater.parent().unwrap()).unwrap();
        std::fs::create_dir(&outside).unwrap();
        stage_binary(&bin);
        std::fs::write(&updater, "#!/bin/sh\nprintf 'SOURCE_UPDATE_REACHED\\n'\n").unwrap();
        std::fs::set_permissions(&updater, std::fs::Permissions::from_mode(0o755)).unwrap();

        let result = invoke_update(&bin, &outside);
        assert!(result.status.success(), "{:?}", result);
        assert_eq!(result.stdout, b"SOURCE_UPDATE_REACHED\n");
        assert!(result.stderr.is_empty());
    }
}
