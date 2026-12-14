use super::selfcontained::run_env;
use crate::cli::EnvArgs;
use burin_tui_util::worktree_lifecycle::{
    plan_path, write_plan, PlanMutation, WorktreeLifecycleCommand, WorktreeLifecyclePlan,
};
use serde_json::json;
use std::collections::BTreeMap;

#[test]
fn env_lifecycle_refresh_requires_force_for_authored_commands() {
    let project = std::env::temp_dir().join(format!(
        "burin-headless-refresh-{}-{}",
        std::process::id(),
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .expect("clock")
            .as_nanos()
    ));
    std::fs::create_dir_all(&project).expect("project");
    let plan = WorktreeLifecyclePlan {
        setup_commands: vec![WorktreeLifecycleCommand {
            id: "authored".into(),
            label: "Authored setup".into(),
            enabled: true,
            command: "./scripts/authored-setup.sh".into(),
            working_directory: ".".into(),
            environment: BTreeMap::new(),
            timeout_seconds: 60,
            reason: None,
        }],
        ..Default::default()
    };
    write_plan(&project, &plan, PlanMutation::Materialize).expect("authored plan");
    let path = plan_path(&project);
    let before = std::fs::read(&path).expect("authored bytes");

    let args = |rest: &[&str]| EnvArgs {
        action: "lifecycle".into(),
        rest: rest.iter().map(|arg| (*arg).into()).collect(),
    };
    let error = run_env(project.to_str().expect("utf8 path"), &args(&["refresh"]))
        .expect_err("headless refresh must fail closed");
    assert!(error.to_string().contains("--force"), "{error}");
    assert_eq!(std::fs::read(&path).expect("preserved bytes"), before);

    let forced = run_env(
        project.to_str().expect("utf8 path"),
        &args(&["refresh", "--force"]),
    )
    .expect("explicit headless force");
    assert_eq!(forced["forced"], json!(true));
    assert!(!std::fs::read_to_string(path)
        .expect("refreshed plan")
        .contains("authored-setup"));
    std::fs::remove_dir_all(project).expect("cleanup");
}
