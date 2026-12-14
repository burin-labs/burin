//! Shared syscall fixture for the public writer and its real workspace consumer.

use std::fs;
use std::os::unix::fs::{symlink, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;

pub fn run(child_test: &str) {
    let fixture = tempfile::TempDir::new().unwrap();
    let library = compile_library(fixture.path());
    run_phases(child_test, fixture.path(), &library);
}

pub fn compile_library(root: &Path) -> PathBuf {
    let library = root.join("parent-swap.so");
    let source = root.join("parent-swap.c");
    fs::write(&source, include_bytes!("parent_swap.c")).unwrap();
    let output = Command::new("cc")
        .args(if cfg!(target_os = "macos") {
            // Raw syscalls deliberately bypass this fixture's own interposer.
            vec![
                "-dynamiclib",
                "-Wall",
                "-Wextra",
                "-Werror",
                "-Wno-deprecated-declarations",
            ]
        } else {
            vec!["-shared", "-fPIC", "-Wall", "-Wextra", "-Werror"]
        })
        .arg(&source)
        .arg("-o")
        .arg(&library)
        .output()
        .expect("compile syscall fault injector");
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    library
}

fn run_phases(child_test: &str, fixture: &Path, library: &Path) {
    for phase in [
        "normal",
        "alias",
        "before-publication",
        "publication",
        "cleanup",
    ] {
        let root = fixture.join(phase);
        let output = Command::new(std::env::current_exe().unwrap())
            .args(["--exact", child_test, "--nocapture"])
            .env("BURIN_PARENT_SWAP_ROOT", &root)
            .env("BURIN_PARENT_SWAP_PHASE", phase)
            .env(
                if cfg!(target_os = "macos") {
                    "DYLD_INSERT_LIBRARIES"
                } else {
                    "LD_PRELOAD"
                },
                library,
            )
            .output()
            .expect("run actual public writer with syscall injection");
        assert!(
            output.status.success(),
            "{phase}: {}\n{}",
            String::from_utf8_lossy(&output.stdout),
            String::from_utf8_lossy(&output.stderr)
        );
        assert!(
            String::from_utf8_lossy(&output.stdout).contains("writer-consumer-reached"),
            "child test did not run"
        );
    }
}

pub fn child(write: impl FnOnce(&Path) -> Result<(), String>, private: bool) {
    let Some(root) = std::env::var_os("BURIN_PARENT_SWAP_ROOT") else {
        return;
    };
    let root = PathBuf::from(root);
    let phase = std::env::var("BURIN_PARENT_SWAP_PHASE").unwrap();
    let parent = root.join("parent");
    let outside = root.join("outside");
    fs::create_dir_all(&parent).unwrap();
    fs::create_dir_all(&outside).unwrap();
    let destination = parent.join("proof.json");
    let foreign = outside.join("proof.json");
    fs::write(&destination, b"original source").unwrap();
    fs::set_permissions(&destination, fs::Permissions::from_mode(0o750)).unwrap();
    fs::write(&foreign, b"outside sentinel").unwrap();
    fs::set_permissions(&foreign, fs::Permissions::from_mode(0o644)).unwrap();
    fs::set_permissions(&outside, fs::Permissions::from_mode(0o755)).unwrap();
    let target = if phase == "alias" {
        symlink(&parent, root.join("alias")).unwrap();
        root.join("alias/proof.json")
    } else {
        destination.clone()
    };
    let result = write(&target);
    println!("writer-consumer-reached phase={phase} outcome={result:?}");
    let swapped = matches!(
        phase.as_str(),
        "before-publication" | "publication" | "cleanup"
    );
    if swapped {
        assert_eq!(fs::read(root.join("boundary-fired")).unwrap(), b"reached");
    }
    assert_eq!(fs::read(&foreign).unwrap(), b"outside sentinel");
    assert_eq!(mode(&foreign), 0o644);
    assert_eq!(mode(&outside), 0o755);
    if swapped {
        assert!(result.is_err(), "a changed parent must not report success");
        let displaced = root.join("displaced");
        assert_eq!(
            fs::read(displaced.join("proof.json")).unwrap(),
            if phase != "publication" {
                b"original source".as_slice()
            } else {
                b"authorized replacement".as_slice()
            }
        );
        assert_eq!(
            fs::read_dir(&displaced).unwrap().count(),
            1,
            "anchored staging cleanup"
        );
        let shadow = fs::read_dir(&outside)
            .unwrap()
            .map(|entry| entry.unwrap().path())
            .find(|path| {
                path.file_name()
                    .unwrap()
                    .to_string_lossy()
                    .contains(".tmp-")
            })
            .expect("known foreign staging control");
        assert_eq!(
            fs::read(shadow).unwrap(),
            b"foreign staged bytes",
            "cleanup removed a foreign file"
        );
    } else {
        result.unwrap();
        assert!(!root.join("boundary-fired").exists());
        assert_eq!(fs::read(&destination).unwrap(), b"authorized replacement");
        assert_eq!(mode(&destination), if private { 0o600 } else { 0o750 });
        assert_eq!(fs::read_dir(&parent).unwrap().count(), 1);
    }
}

fn mode(path: &Path) -> u32 {
    fs::metadata(path).unwrap().permissions().mode() & 0o777
}
