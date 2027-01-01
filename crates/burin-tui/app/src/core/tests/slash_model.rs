use super::super::actions::{settle_pending_checkpoint_submission, submit_prompt};
use super::*;
use burin_tui_engine::ChannelTransport;
use burin_tui_host::McpClientSecretStore;
use burin_tui_state::{AgentMode, Overlay, TimelineKind};
use serde_json::{json, Value};
use std::process::Command;

fn acknowledge_model_request(
    app: &mut App,
    transport: &ChannelTransport,
    req_rx: &mut tokio::sync::mpsc::UnboundedReceiver<Value>,
    model_request: &Value,
) -> Value {
    assert!(app.handle_model_config_response(&model_request["id"]));
    app.request_queued_model_config_change(transport)
        .expect("send thought-level follow-up");
    let thought_request = req_rx.try_recv().expect("thought-level request");
    assert_eq!(
        thought_request["params"]["configId"],
        json!("thought_level")
    );
    assert!(app.handle_model_config_response(&thought_request["id"]));
    thought_request
}

fn git(root: &std::path::Path, args: &[&str]) {
    let status = Command::new("git")
        .current_dir(root)
        .args(args)
        .status()
        .expect("run git");
    assert!(status.success(), "git {args:?} failed");
}

fn same_existing_path(actual: &str, expected: &std::path::Path) -> bool {
    if actual == expected.to_string_lossy() {
        return true;
    }
    let Some(actual) = std::path::Path::new(actual).canonicalize().ok() else {
        return false;
    };
    let Some(expected) = expected.canonicalize().ok() else {
        return false;
    };
    actual == expected
}

pub(super) fn init_git_repo() -> tempfile::TempDir {
    let dir = crate::core::tests::canonical_tempdir().unwrap();
    git(dir.path(), &["init", "-q", "-b", "main"]);
    git(dir.path(), &["config", "user.email", "checkpoint@test"]);
    git(dir.path(), &["config", "user.name", "Checkpoint Test"]);
    git(dir.path(), &["config", "commit.gpgsign", "false"]);
    std::fs::write(dir.path().join("tracked.txt"), "base\n").unwrap();
    git(dir.path(), &["add", "."]);
    git(dir.path(), &["commit", "-q", "-m", "seed"]);
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    dir
}

#[cfg(unix)]
fn executable_temp_dir() -> tempfile::TempDir {
    tempfile::Builder::new()
        .prefix("slash-model-")
        .tempdir()
        .expect("executable temp dir")
}

mod catalog_and_apply;
mod settings_and_environment;
