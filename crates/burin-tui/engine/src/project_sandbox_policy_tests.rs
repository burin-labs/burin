use std::fs;

use super::*;
use crate::sandbox::{load_sandbox_config_from_process, BURIN_PROJECT_SANDBOX_CONFIG_ENV};

struct Fixture {
    _guard: burin_tui_util::test_env::EnvGuard,
    home: tempfile::TempDir,
    project: tempfile::TempDir,
    config_dir: tempfile::TempDir,
}

fn fixture() -> Fixture {
    let home = tempfile::TempDir::new().expect("home");
    let project = tempfile::TempDir::new().expect("project");
    let config_dir = tempfile::TempDir::new().expect("config dir");
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "BURIN_SANDBOX_CONFIG",
        BURIN_PROJECT_SANDBOX_CONFIG_ENV,
        "BURIN_TUI_CONFIG_DIR",
        "XDG_CACHE_HOME",
        "UV_CACHE_DIR",
    ]);
    guard.remove("XDG_CACHE_HOME");
    guard.remove("UV_CACHE_DIR");
    guard.set("HOME", home.path());
    guard.set("USERPROFILE", home.path());
    guard.set("BURIN_TUI_CONFIG_DIR", config_dir.path());
    fs::create_dir_all(project.path().join(".burin")).expect("project .burin");
    Fixture {
        _guard: guard,
        home,
        project,
        config_dir,
    }
}

const DECLARED: &str = r#"{"process":{"allow_tcp_loopback":true,"grants":["burin-build-slots"],"network_allow":["packages.example.org"]}}"#;

#[test]
fn reviewing_creates_no_grant_and_changed_bytes_cannot_be_approved() {
    let fx = fixture();
    let path = fx.project.path().join(PROJECT_SANDBOX_POLICY_PATH);
    fs::write(&path, DECLARED).unwrap();
    let state = load_sandbox_config_from_process(Some(fx.project.path()))
        .unwrap()
        .project_policy;
    let review = state.review(fx.project.path()).unwrap();
    let requested = fs::canonicalize(fx.home.path())
        .unwrap()
        .join(".burin/build-slots");
    assert!(review.has_permissions());
    assert_eq!(review.network_allow(), ["packages.example.org:443"]);
    assert_eq!(review.requested_write_roots(), vec![requested.clone()]);
    assert!(!requested.exists(), "showing access cannot create it");
    assert!(!fx.config_dir.path().join("sandbox.json").exists());
    fs::write(&path, format!("{DECLARED}\n")).unwrap();
    assert!(approve_project_sandbox_review(&review)
        .unwrap_err()
        .downcast_ref::<ProjectPolicyChanged>()
        .is_some());
    assert!(!requested.exists());
    assert!(!fx.config_dir.path().join("sandbox.json").exists());
    assert!(state
        .review(fx.project.path())
        .unwrap_err()
        .downcast_ref::<ProjectPolicyChanged>()
        .is_some());
    let fresh = review_project_sandbox_policy(fx.project.path()).unwrap();
    approve_project_sandbox_review(&fresh).unwrap();
    assert!(requested.is_dir());
    assert_eq!(
        load_sandbox_config_from_process(Some(fx.project.path()))
            .unwrap()
            .project_policy
            .source,
        ProjectPolicySource::Approved
    );
}

#[test]
fn empty_request_is_distinct_from_invalid_or_duplicate_grants() {
    let fx = fixture();
    let path = fx.project.path().join(PROJECT_SANDBOX_POLICY_PATH);
    fs::write(&path, "{}").unwrap();
    assert!(!review_project_sandbox_policy(fx.project.path())
        .unwrap()
        .has_permissions());
    for raw in [
        r#"{"process":{"grants":["burin-build-slots","burin-build-slots"]}}"#,
        r#"{"process":{"grants":["unknown-grant"]}}"#,
        r#"{"process":{"write_roots":["/tmp"]}}"#,
    ] {
        fs::write(&path, raw).unwrap();
        assert!(
            review_project_sandbox_policy(fx.project.path()).is_err(),
            "{raw}"
        );
        assert!(!fx.home.path().join(".burin/build-slots").exists());
    }
}

#[test]
fn approval_edit_holds_document_lock_and_preserves_other_fields() {
    let fx = fixture();
    let path = fx.config_dir.path().join("sandbox.json");
    fs::write(&path, r#"{"futureSetting":{"keep":true}}"#).unwrap();
    let value = "a".repeat(64);
    edit_approvals(&path, |approved| {
        let competing = fs::OpenOptions::new()
            .read(true)
            .write(true)
            .open(burin_tui_util::config_file::lock_path(&path))
            .unwrap();
        assert!(matches!(
            competing.try_lock(),
            Err(std::fs::TryLockError::WouldBlock)
        ));
        approved.push(value.clone());
    })
    .unwrap();
    let saved: Value = serde_json::from_str(&fs::read_to_string(&path).unwrap()).unwrap();
    assert_eq!(saved["futureSetting"]["keep"], true);
    assert_eq!(saved[APPROVED_FIELD], json!([value]));
    fs::OpenOptions::new()
        .read(true)
        .write(true)
        .open(burin_tui_util::config_file::lock_path(&path))
        .unwrap()
        .try_lock()
        .unwrap();
}

/// The checkout can rewrite its own grant file, so only the person's approval
/// of those exact bytes may open it. Each arm flips one input and must flip
/// the decision: unapproved, approved, edited after approval, revoked.
#[test]
fn a_workspace_policy_grants_only_the_bytes_the_person_approved() {
    let fx = fixture();
    let policy = fx.project.path().join(PROJECT_SANDBOX_POLICY_PATH);
    fs::write(&policy, DECLARED).expect("declare grants");
    let load = || load_sandbox_config_from_process(Some(fx.project.path())).expect("load");

    let unapproved = load();
    assert_eq!(
        unapproved.project_policy.source,
        ProjectPolicySource::Unapproved
    );
    assert!(unapproved.process.write_roots.is_empty());
    assert!(!unapproved.process.allow_tcp_loopback);
    assert!(unapproved.project_grants.is_empty());
    assert!(unapproved.network_allow.is_empty());
    let notice = unapproved
        .project_policy
        .notice()
        .expect("an unapproved file is announced");
    assert!(notice.contains("Review project permissions"), "{notice}");
    assert!(!notice.contains("burin headless"), "{notice}");

    let approval = approve_project_sandbox_policy(fx.project.path()).expect("approve");
    assert_eq!(approval["sha256"], digest(DECLARED.as_bytes()));
    assert!(fx.config_dir.path().join("sandbox.json").is_file());
    let approved = load();
    assert_eq!(
        approved.project_policy.source,
        ProjectPolicySource::Approved
    );
    assert_eq!(
        approved.project_grants,
        vec!["burin-build-slots".to_string()]
    );
    assert!(approved.process.allow_tcp_loopback);
    assert_eq!(approved.network_allow, ["packages.example.org:443"]);
    let slots = fs::canonicalize(fx.home.path().join(".burin/build-slots")).expect("slots");
    assert_eq!(
        approved
            .process
            .write_roots
            .iter()
            .map(|root| fs::canonicalize(root).expect("root"))
            .collect::<Vec<_>>(),
        vec![slots]
    );
    assert_eq!(approved.project_policy.notice(), None);

    // Any edit, here only whitespace, is a different file the person never saw.
    fs::write(&policy, format!("{DECLARED}\n")).expect("edit grants");
    let edited = load();
    assert_eq!(
        edited.project_policy.source,
        ProjectPolicySource::Unapproved
    );
    assert!(edited.process.write_roots.is_empty());
    assert!(edited.network_allow.is_empty());

    fs::write(&policy, DECLARED).expect("restore grants");
    revoke_project_sandbox_policy(fx.project.path(), None).expect("revoke");
    assert_eq!(
        load().project_policy.source,
        ProjectPolicySource::Unapproved
    );
    assert!(revoke_project_sandbox_policy(fx.project.path(), None).is_err());
}

#[test]
fn network_only_project_request_is_visible_and_requires_approval() {
    let fx = fixture();
    fs::write(
        fx.project.path().join(PROJECT_SANDBOX_POLICY_PATH),
        r#"{"process":{"network_allow":["packages.example.org:8443"]}}"#,
    )
    .unwrap();
    let review = review_project_sandbox_policy(fx.project.path()).unwrap();
    assert!(review.has_permissions());
    assert_eq!(review.network_allow(), ["packages.example.org:8443"]);
    assert!(load_sandbox_config_from_process(Some(fx.project.path()))
        .unwrap()
        .network_allow
        .is_empty());
    approve_project_sandbox_review(&review).unwrap();
    assert_eq!(
        load_sandbox_config_from_process(Some(fx.project.path()))
            .unwrap()
            .network_allow,
        ["packages.example.org:8443"]
    );
}

#[test]
fn combined_user_and_project_destinations_share_one_limit() {
    let fx = fixture();
    let hosts: Vec<String> = (0..128).map(|i| format!("user-{i}.example.org")).collect();
    fs::write(
        fx.config_dir.path().join("sandbox.json"),
        serde_json::to_vec(&json!({"process": {"network_allow": hosts}})).unwrap(),
    )
    .unwrap();
    let project = fx.project.path().join(PROJECT_SANDBOX_POLICY_PATH);
    fs::write(
        &project,
        r#"{"process":{"network_allow":["user-0.example.org"]}}"#,
    )
    .unwrap();
    approve_project_sandbox_policy(fx.project.path()).unwrap();
    assert_eq!(
        load_sandbox_config_from_process(Some(fx.project.path()))
            .unwrap()
            .network_allow
            .len(),
        128
    );
    fs::write(
        &project,
        r#"{"process":{"network_allow":["another.example.org"]}}"#,
    )
    .unwrap();
    approve_project_sandbox_policy(fx.project.path()).unwrap();
    let error = load_sandbox_config_from_process(Some(fx.project.path())).unwrap_err();
    assert!(error.to_string().contains("128 destinations"), "{error}");
}

/// A repository cannot approve itself, and approval keeps the person's own
/// policy fields and refuses a file the loader would reject.
#[test]
fn approval_lives_only_in_the_persons_policy_and_keeps_its_other_fields() {
    let fx = fixture();
    let policy = fx.project.path().join(PROJECT_SANDBOX_POLICY_PATH);
    let self_approving = format!(
        r#"{{"process":{{"grants":["burin-build-slots"]}},"approved_project_policies":["{}"]}}"#,
        "0".repeat(64)
    );
    fs::write(&policy, &self_approving).expect("self-approving policy");
    let error = approve_project_sandbox_policy(fx.project.path()).expect_err("self approval");
    assert!(format!("{error:#}").contains("approvals"), "{error:#}");
    // Approving its digest in the person's file still cannot load it.
    let user = fx.config_dir.path().join("sandbox.json");
    fs::write(
        &user,
        format!(
            r#"{{"approved_project_policies":["{}"]}}"#,
            digest(self_approving.as_bytes())
        ),
    )
    .expect("user approval");
    assert!(load_sandbox_config_from_process(Some(fx.project.path())).is_err());

    fs::write(&policy, DECLARED).expect("declare grants");
    fs::write(
        &user,
        r#"{"process":{"allow_tcp_loopback":true,"future_process":{"setting":"keep"}},"future_policy":{"setting":"keep"}}"#,
    )
    .expect("user policy");
    approve_project_sandbox_policy(fx.project.path()).expect("approve");
    let stored: serde_json::Value =
        serde_json::from_str(&fs::read_to_string(&user).expect("read user")).expect("json");
    assert_eq!(stored["process"]["allow_tcp_loopback"], true);
    assert_eq!(stored["process"]["future_process"]["setting"], "keep");
    assert_eq!(stored["future_policy"]["setting"], "keep");
    assert_eq!(
        stored["approved_project_policies"],
        serde_json::json!([digest(DECLARED.as_bytes())])
    );
}

/// A project that declares uv gets write access to uv's own cache and the
/// launch variable that points uv at it; nothing else under the cache
/// directory opens, an undeclared project gets nothing, and a policy that
/// withholds the grant turns it off.
#[test]
fn a_uv_project_gets_its_cache_grant_and_nothing_wider() {
    let fx = fixture();
    let load = || load_sandbox_config_from_process(Some(fx.project.path())).expect("load");
    let home = fs::canonicalize(fx.home.path()).unwrap();
    let uv_cache = home.join(".cache/uv");
    let sibling = home.join(".cache/pip/x");

    let undeclared = load();
    assert!(undeclared.default_grants.is_empty());
    assert!(undeclared.process.write_roots.is_empty());
    assert!(undeclared.grant_environment.is_empty());
    assert!(!uv_cache.exists(), "an undeclared project creates nothing");

    fs::write(
        fx.project.path().join("pyproject.toml"),
        "[project]\nname = \"plain\"\n",
    )
    .unwrap();
    assert!(
        load().default_grants.is_empty(),
        "pyproject alone is not uv"
    );

    let declarations: [fn(&Path); 2] = [
        |root| fs::write(root.join("uv.lock"), "version = 1\n").unwrap(),
        |root| {
            fs::write(
                root.join("pyproject.toml"),
                "[project]\nname = \"p\"\n[tool.uv]\npackage = false\n",
            )
            .unwrap()
        },
    ];
    for declare in declarations {
        let _ = fs::remove_file(fx.project.path().join("uv.lock"));
        declare(fx.project.path());
        let declared = load();
        let granted = fs::canonicalize(&uv_cache).expect("the grant creates uv's cache");
        let granted = granted.to_string_lossy().into_owned();
        assert_eq!(declared.default_grants, vec!["uv-cache".to_string()]);
        assert_eq!(declared.process.write_roots, vec![granted.clone()]);
        assert_eq!(
            declared.grant_environment.get("UV_CACHE_DIR"),
            Some(&granted)
        );
        assert!(
            !declared
                .process
                .write_roots
                .iter()
                .any(|root| sibling.starts_with(root) || home.starts_with(root)),
            "only uv's own cache is writable, not {} or the home",
            sibling.display()
        );
    }

    fs::write(
        fx.config_dir.path().join("sandbox.json"),
        r#"{"process":{"withheld_grants":["uv-cache"]}}"#,
    )
    .unwrap();
    let withheld = load();
    assert_eq!(withheld.withheld_grants, vec!["uv-cache".to_string()]);
    assert!(withheld.default_grants.is_empty());
    assert!(withheld.process.write_roots.is_empty());
    assert!(withheld.grant_environment.is_empty());

    fs::write(
        fx.config_dir.path().join("sandbox.json"),
        r#"{"process":{"withheld_grants":["burin-build-slots"]}}"#,
    )
    .unwrap();
    assert!(
        load_sandbox_config_from_process(Some(fx.project.path())).is_err(),
        "only a default grant can be withheld"
    );
}
