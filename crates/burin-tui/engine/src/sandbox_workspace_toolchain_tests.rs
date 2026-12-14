use super::*;
use crate::test_support::SANDBOX_ENV_LOCK;
use harn_vm::orchestration::{pop_execution_policy, push_execution_policy, CapabilityPolicy};
use harn_vm::process_sandbox::{check_fs_path_scope, FsAccess};

fn with_policy<T>(project: &Path, config: AcpSandboxConfig, f: impl FnOnce() -> T) -> T {
    struct PolicyGuard;
    impl Drop for PolicyGuard {
        fn drop(&mut self) {
            pop_execution_policy();
        }
    }
    push_execution_policy(CapabilityPolicy {
        sandbox_profile: config.requested_profile.expect("explicit profile"),
        workspace_roots: vec![project.display().to_string()],
        read_only_roots: config.read_only_roots,
        process_sandbox: Box::new(config.process),
        ..CapabilityPolicy::default()
    });
    let _guard = PolicyGuard;
    f()
}

fn writable_under_policy(project: &Path, config: AcpSandboxConfig, path: &Path) -> bool {
    with_policy(project, config, || {
        check_fs_path_scope(path, FsAccess::Write).is_ok()
    })
}

#[test]
fn workspace_toolchain_root_keeps_workspace_writes_and_explicit_policy() {
    let _lock = SANDBOX_ENV_LOCK
        .lock()
        .unwrap_or_else(|error| error.into_inner());
    let fixture = tempfile::tempdir().expect("fixture");
    let project = fixture.path().join("project");
    let cargo = project.join(".burin/headless-cache/cargo-home");
    let sibling = fixture.path().join("project-cargo");
    std::fs::create_dir_all(cargo.join("advisory-dbs")).expect("workspace cargo cache");
    std::fs::create_dir_all(&sibling).expect("external cargo home");
    let cargo = cargo
        .canonicalize()
        .expect("canonical workspace cargo home");
    let sibling = sibling
        .canonicalize()
        .expect("canonical external cargo home");
    let env = burin_tui_util::test_env::EnvGuard::new(&["CARGO_HOME"]);
    env.set("CARGO_HOME", &cargo);

    let cases: serde_json::Value = serde_json::from_str(include_str!(
        "../../../../spec/toolchain-workspace-scope-fixtures.json"
    ))
    .expect("shared workspace-scope cases");
    for case in cases.as_array().expect("case list") {
        let candidate = project
            .join(case["candidate"].as_str().expect("candidate"))
            .canonicalize()
            .expect("existing candidate");
        env.set("CARGO_HOME", &candidate);
        let config = acp_sandbox_config(SandboxConfig::default(), &[], &project);
        assert_eq!(
            config
                .read_only_roots
                .contains(&candidate.display().to_string()),
            case["readOnly"].as_bool().expect("expected mode"),
            "workspace scope for {}",
            candidate.display()
        );
    }
    env.set("CARGO_HOME", &cargo);

    let automatic = acp_sandbox_config(SandboxConfig::default(), &[], &project);
    assert!(
        !automatic
            .read_only_roots
            .contains(&cargo.display().to_string()),
        "a workspace cache must not become read-only"
    );
    assert!(
        writable_under_policy(&project, automatic, &cargo.join("advisory-dbs/db.lock")),
        "Harn must permit the workspace advisory lock"
    );

    let explicit = acp_sandbox_config(
        SandboxConfig {
            external_read_roots: vec![cargo.display().to_string()],
            ..SandboxConfig::default()
        },
        &[],
        &project,
    );
    assert!(
        explicit
            .read_only_roots
            .contains(&cargo.display().to_string()),
        "an explicitly requested read-only root must remain read-only"
    );
    env.set("CARGO_HOME", &sibling);
    let external = acp_sandbox_config(SandboxConfig::default(), &[], &project);
    assert!(
        external
            .read_only_roots
            .contains(&sibling.display().to_string()),
        "a sibling whose name starts with the workspace must stay read-only"
    );
    assert!(
        !writable_under_policy(&project, external, &sibling.join("external-write")),
        "Harn must refuse writes to the external toolchain"
    );
}
