use super::*;

fn failed_root() -> std::io::Result<tempfile::TempDir> {
    Err(std::io::Error::new(
        std::io::ErrorKind::PermissionDenied,
        "probe fixture",
    ))
}

#[test]
fn a_probe_root_failure_is_not_a_host_refusal() {
    let preflight = preflight_sandbox_with_root(&SandboxConfig::default(), failed_root);
    assert!(matches!(preflight, SandboxPreflight::Unmeasured { .. }));
}

#[test]
fn an_unresolved_probe_program_is_not_a_successful_measurement() {
    let root = tempfile::tempdir().unwrap();
    let preflight = preflight_sandbox_for_program(
        &SandboxConfig::default(),
        root.path(),
        Err(std::io::Error::new(
            std::io::ErrorKind::NotFound,
            "probe fixture",
        )),
    );
    assert!(matches!(preflight, SandboxPreflight::Unmeasured { .. }));
}

#[test]
fn failed_probe_setup_cannot_mutate_either_test_profile() {
    let home = tempfile::tempdir().unwrap();
    let path = home.path().join("config.json");
    let original = r#"{"sandboxProfile":"worktree","other":true}"#;
    std::fs::write(&path, original).unwrap();
    let result = std::panic::catch_unwind(|| {
        declare_test_profile(
            home.path(),
            preflight_sandbox_with_root(&SandboxConfig::default(), failed_root),
        );
    });
    assert!(
        result.is_err(),
        "a missing measurement must fail the test setup"
    );
    assert_eq!(
        burin_tui_durable_file::read_to_string(&path).unwrap(),
        original
    );

    let mut sandbox = SandboxConfig::default();
    let profile = sandbox.profile;
    let result = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
        relax_test_profile(
            &mut sandbox,
            preflight_sandbox_with_root(&SandboxConfig::default(), failed_root),
        );
    }));
    assert!(result.is_err());
    assert_eq!(sandbox.profile, profile);

    assert!(!test_host_requires_opt_out(SandboxPreflight::Prepared));
    assert!(test_host_requires_opt_out(SandboxPreflight::Refused {
        reason: "measured unavailable".into(),
        cause: SandboxRefusalCause::Unclassified,
    }));
}
