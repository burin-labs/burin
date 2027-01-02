//! Unit tests for the host responder and its permission policy.

mod approval_policy_tests;
mod credential_tests;
mod folders_tests;
mod peer_message_boundary_tests;
mod permission_policy_tests;
mod presence_boundary_tests;
mod project_tests;
mod runtime_tests;
mod settings_tests;
pub(crate) mod test_env;

use super::*;
use tempfile::TempDir;

use crate::tool_surface::static_check_host_capabilities;

pub(super) use test_env::{credential_store_resolution, EnvGuard};

fn responder(root: &Path) -> BurinHostResponder {
    BurinHostResponder::new(root.to_path_buf())
}

fn ok(resp: HostResponse) -> Value {
    match resp {
        HostResponse::Ok(v) => v,
        HostResponse::Err { code, message } => {
            panic!("expected Ok, got Err({code}, {message})")
        }
    }
}

fn permission_params(title: &str, raw_input: Value) -> Value {
    json!({
        "sessionId": "test-session",
        "toolCall": {
            "toolCallId": "test-tool-call",
            "title": title,
            "rawInput": raw_input
        },
        "options": [
            { "optionId": "grant-once-token", "name": "Allow", "kind": "allow_once" },
            { "optionId": "grant-session-token", "name": "Allow for this session", "kind": "allow_always" },
            { "optionId": "reject-token", "name": "Reject", "kind": "reject_once" }
        ]
    })
}

pub(super) fn host_call(r: &BurinHostResponder, name: &str, args: Value) -> Value {
    ok(r.respond("host/call", &json!({ "name": name, "args": args })))
}

#[test]
fn capabilities_advertise_only_host_owned_ops() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let manifest = r.capabilities();
    assert_eq!(
        manifest["credentials"],
        json!(["delete", "get", "list", "set"])
    );
    assert_eq!(manifest["interaction"], json!(["ask"]));
    assert_eq!(
        manifest["project"],
        json!([
            "file_index",
            "mcp_config",
            "metadata_get",
            "metadata_save",
            "metadata_set",
            "peer_message",
            "peer_presence",
            "skills"
        ])
    );
    assert_eq!(
        manifest["workspace"],
        json!([
            "compare_swap_text",
            "keep_for_review",
            "project_root",
            "project_root_aliases"
        ])
    );
    assert_eq!(
        manifest["runtime"],
        json!([
            "pipeline_input",
            "read_resource",
            "set_abandonment",
            "set_completion_receipt",
            "set_context_assembly",
            "set_feature_audit",
            "set_peer_coordination",
            "set_resolved_flags",
            "set_result"
        ])
    );
    assert!(
        manifest.get("web").is_none(),
        "web moved into lib/tools/web.harn"
    );
    // Detection (`list`/`scan`) is no longer asked of a host: it is projected
    // from one registry and probed in `lib/host/env-detect.harn`. The one env
    // question a host still owns is which platform it is.
    assert_eq!(manifest["env"], json!(["host"]));
    assert_eq!(
        manifest["prmonitor"],
        json!([
            "append_supervision",
            "commit_and_push",
            "gh_snapshot",
            "log_query",
            "now_iso",
            "persist_bundle",
            "persist_report",
            "prepare_worktree",
            "resolve_repository",
            "run_commands",
            "schedule_iso"
        ])
    );
    assert!(manifest.get("process").is_none());
    assert!(manifest.get("git").is_none());

    let canonical = static_check_host_capabilities();
    let manifest = manifest.as_object().expect("manifest object");
    for (capability, ops) in manifest {
        let canonical_ops = canonical
            .get(capability.as_str())
            .and_then(Value::as_array)
            .unwrap_or_else(|| panic!("{capability} missing from canonical manifest"));
        let ops = ops
            .as_array()
            .unwrap_or_else(|| panic!("{capability} ops must be an array"));
        for op in ops {
            assert!(
                canonical_ops.contains(op),
                "{capability}.{} is not canonical",
                op.as_str().unwrap_or("<non-string>")
            );
        }
    }
}

#[test]
#[cfg(unix)]
fn prmonitor_gh_snapshot_uses_gh_cli() {
    let dir = TempDir::new().unwrap();
    let bin = dir.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let gh = bin.join("gh");
    burin_tui_util::test_exec::publish_shell_stub(
        &gh,
        r#"printf '%s\n' '{"number":2889,"title":"Fix host gap","url":"https://github.com/example-org/example-repo/pull/2889","headRefName":"feature/pr-monitor","baseRefName":"main","headRefOid":"abc123","mergeable":"MERGEABLE","merged":false,"updatedAt":"2026-06-22T00:00:00Z","statusCheckRollup":[{"name":"ci","workflowName":"CI","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-06-22T00:00:30Z","completedAt":"2026-06-22T00:01:00Z","detailsUrl":"https://ci.example/run"}],"reviews":[{"author":{"login":"reviewer"},"state":"APPROVED","submittedAt":"2026-06-22T00:01:00Z"}]}'
"#,
    );
    let old_path = std::env::var_os("PATH").unwrap_or_default();
    let env = EnvGuard::new(&["PATH"]);
    let path =
        std::env::join_paths(std::iter::once(bin.clone()).chain(std::env::split_paths(&old_path)))
            .unwrap();
    env.set("PATH", path);

    let r = responder(dir.path());
    let snapshot = host_call(
        &r,
        "prmonitor.gh_snapshot",
        json!({
            "repository": "example-org/example-repo",
            "pr_number": 2889,
            "project_root": dir.path().to_string_lossy(),
        }),
    );

    assert_eq!(snapshot["pullRequestNumber"], json!(2889));
    assert_eq!(snapshot["title"], json!("Fix host gap"));
    assert_eq!(snapshot["headRef"], json!("feature/pr-monitor"));
    assert_eq!(snapshot["baseRef"], json!("main"));
    assert_eq!(snapshot["headSHA"], json!("abc123"));
    assert_eq!(snapshot["mergeable"], json!(true));
    assert_eq!(snapshot["checks"][0]["name"], json!("ci"));
    assert_eq!(snapshot["checks"][0]["workflowName"], json!("CI"));
    assert_eq!(
        snapshot["checks"][0]["startedAt"],
        json!("2026-06-22T00:00:30Z")
    );
    assert_eq!(
        snapshot["checks"][0]["completedAt"],
        json!("2026-06-22T00:01:00Z")
    );
    assert_eq!(
        snapshot["checks"][0]["detailsURL"],
        json!("https://ci.example/run")
    );
    assert_eq!(snapshot["reviews"][0]["author"], json!("reviewer"));
}

#[test]
fn prmonitor_persist_bundle_writes_workflow_json() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());

    let path = host_call(
        &r,
        "prmonitor.persist_bundle",
        json!({
            "project_root": dir.path().to_string_lossy(),
            "pr_number": 7,
            "bundle": { "id": "pr-monitor-7", "repository": "owner/repo" },
        }),
    );

    let path = PathBuf::from(path.as_str().expect("persist path"));
    assert!(path.ends_with(".burin/workflows/pr-monitor/pr-7/bundle.json"));
    let saved: Value = serde_json::from_str(&std::fs::read_to_string(path).unwrap()).unwrap();
    assert_eq!(saved["id"], json!("pr-monitor-7"));
    assert_eq!(saved["repository"], json!("owner/repo"));
}

#[test]
fn env_host_answers_and_detection_is_not_a_host_call() {
    let dir = TempDir::new().unwrap();
    std::fs::write(dir.path().join("go.mod"), "module example.com/x\n").unwrap();
    let r = responder(dir.path());

    // Positive control: this host still answers the one env question it owns.
    let host = host_call(&r, "env.host", json!({}));
    assert!(host.is_string());

    // `env.scan` and `env.list` used to be answered here with an empty tool
    // array, which a caller could not tell apart from a machine with no tools.
    // Detection moved to `lib/host/env-detect.harn`, so asking this host is now
    // refused by name rather than answered with nothing.
    for op in ["env.scan", "env.list"] {
        match r.respond("host/call", &json!({ "name": op, "args": {} })) {
            HostResponse::Err { message, .. } => assert!(
                message.contains(op),
                "refusal for {op} must name the operation, got: {message}"
            ),
            other => panic!("{op} must be refused, not answered with nothing: {other:?}"),
        }
    }
}

#[test]
fn interaction_ask_returns_headless_best_effort_sentinel() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let answer = host_call(
        &r,
        "interaction.ask",
        json!({ "question": "Which output format should I use?" }),
    );
    let text = answer.as_str().expect("ask sentinel should be a string");
    assert!(
        text.contains("No human is present"),
        "sentinel must explain why there is no direct answer: {text}"
    );
    assert!(
        text.contains("Proceed best-effort"),
        "sentinel must tell headless agents to continue instead of blocking: {text}"
    );
}

#[test]
fn builtin_call_ask_user_dispatches_without_blocking() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    // ask_user has no interactive UI in this runtime, so it must dispatch to
    // non-blocking best-effort guidance and return a string response, never
    // block on input or error. The guidance wording is model-facing prose
    // owned by `dispatch_interaction`, not pinned here.
    let answer = ok(r.respond(
        "builtin_call",
        &json!({
            "name": "ask_user",
            "args": [{ "question": "Which output format should I use?" }],
        }),
    ));
    assert!(
        answer.as_str().is_some(),
        "ask_user must resolve to a string response, got {answer}"
    );
}

#[test]
fn question_observer_presents_the_actual_question_without_changing_the_answer() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let questions = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
    let observed = questions.clone();
    r.set_question_observer(Some(crate::QuestionObserver(std::sync::Arc::new(
        move |question| {
            observed.lock().unwrap().push(question.to_string());
        },
    ))));
    let request = json!({"name": "ask_user", "args": [{"question": "Which output format?"}]});
    let answer = ok(r.respond("builtin_call", &request));
    assert_eq!(*questions.lock().unwrap(), vec!["Which output format?"]);
    r.set_question_observer(None);
    assert_eq!(ok(r.respond("builtin_call", &request)), answer);
    assert_eq!(questions.lock().unwrap().len(), 1);
}

#[test]
fn builtin_call_unknown_host_bridge_tool_fails_loudly() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    match r.respond(
        "builtin_call",
        &json!({
            "name": "dashboard_get_state",
            "args": [{}],
        }),
    ) {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_METHOD_NOT_FOUND);
            assert!(message.contains("dashboard_get_state"), "{message}");
        }
        other => panic!("unsupported host-bridge tool should fail loudly: {other:?}"),
    }
}

#[test]
fn host_has_uses_the_thin_manifest() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    assert_eq!(
        ok(r.respond(
            "host/has",
            &json!({ "capability": "workspace", "op": "project_root" }),
        )),
        json!(true)
    );
    assert_eq!(
        ok(r.respond(
            "host/has",
            &json!({ "capability": "credentials", "op": "set" }),
        )),
        json!(true)
    );
    assert_eq!(
        ok(r.respond(
            "host/has",
            &json!({ "capability": "interaction", "op": "ask" }),
        )),
        json!(true)
    );
    assert_eq!(
        ok(r.respond(
            "host/has",
            &json!({ "capability": "project", "op": "skills" }),
        )),
        json!(true)
    );
    assert_eq!(
        ok(r.respond(
            "host/has",
            &json!({ "capability": "project", "op": "mcp_config" }),
        )),
        json!(true)
    );
    assert_eq!(
        ok(r.respond(
            "host/has",
            &json!({ "capability": "project", "op": "diagnose_environment" }),
        )),
        json!(false),
        "environment diagnosis moved into lib/host/env-diagnose.harn"
    );
    assert_eq!(
        ok(r.respond("host/has", &json!({ "capability": "web", "op": "fetch" }),)),
        json!(false),
        "web.* host capability was retired; web tools run in Harn"
    );
    assert_eq!(
        ok(r.respond(
            "host/has",
            &json!({ "capability": "prmonitor", "op": "gh_snapshot" }),
        )),
        json!(true)
    );
    assert_eq!(
        ok(r.respond(
            "host/has",
            &json!({ "capability": "process", "op": "exec" }),
        )),
        json!(false)
    );
}

/// `host/has` and `host/capabilities` share one availability owner. A run
/// without a spend ceiling refuses every worker start, so neither may offer
/// workers: has() saying yes turned on worker tools and daemon idling for a
/// coordinator whose every start would be refused.
#[test]
fn host_has_withholds_workers_without_a_spend_ceiling() {
    let dir = TempDir::new().unwrap();
    let has_start = |r: &BurinHostResponder| {
        ok(r.respond(
            "host/has",
            &json!({ "capability": "workers", "op": "start" }),
        ))
    };
    let unceilinged = responder(dir.path());
    assert_eq!(has_start(&unceilinged), json!(false));
    assert!(unceilinged.capabilities().get("workers").is_none());
    assert!(!unceilinged.runs_workers());

    let ceilinged = BurinHostResponder::with_config(
        dir.path().to_path_buf(),
        HostConfig {
            workers: crate::workers::WorkersConfig {
                pool_ceiling_usd: Some(1.0),
                ..Default::default()
            },
            ..HostConfig::default()
        },
    );
    let offered = cfg!(unix);
    assert_eq!(has_start(&ceilinged), json!(offered));
    assert_eq!(ceilinged.capabilities().get("workers").is_some(), offered);
}

#[test]
fn startup_grounding_warns_for_manifestless_root() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());

    let grounding = r.prepare_session_grounding("");

    // A manifestless root surfaces exactly one startup advisory to the user.
    // The advisory wording is host narration owned by `env_diagnosis.rs` and
    // is not pinned here.
    assert_eq!(grounding.user_messages.len(), 1);
    // Presenting startup facts must not run or persist an environment scan.
    assert!(!dir
        .path()
        .join(".burin")
        .join("env-diagnosis.json")
        .exists());
}

#[test]
fn unsupported_host_calls_fail_with_typed_method_not_found() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    for name in [
        "workspace.search",
        "workspace.read_text",
        "project.scan",
        "git.get_branch",
        "process.exec",
    ] {
        match r.respond("host/call", &json!({ "name": name, "args": {} })) {
            HostResponse::Err { code, message } => {
                assert_eq!(code, JSONRPC_METHOD_NOT_FOUND, "{name}");
                assert!(message.contains(name), "{name}: {message}");
            }
            other => panic!("{name} must fail with typed unsupported, got {other:?}"),
        }
    }
}

#[test]
fn bootstrap_safety_floor_hard_denies_direct_project_wipe_under_auto_approve() {
    // AutoApprove is the headless default. The Harn-free bootstrap sentinel
    // must still prevent the direct workspace wipe it owns.
    let dir = TempDir::new().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let r = responder(&root);
    for command in ["rm -rf .", "rm -fr ./", "rm -rf ./*", "rm -rf *"] {
        let decision = ok(r.respond(
            burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
            &permission_params("run", json!({ "command": command })),
        ));
        assert_eq!(
            decision["outcome"]["outcome"], "cancelled",
            "floor must deny: {command}"
        );
        assert_eq!(
            decision["_meta"]["burin"]["safetyFloor"]["blocked"], true,
            "floor meta missing: {command}"
        );
    }
}

#[test]
fn safety_floor_allows_normal_run_commands_under_auto_approve() {
    let dir = TempDir::new().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let r = responder(&root);
    for command in [
        "git status",
        "cargo build",
        "npm test",
        "rm -rf node_modules",
        "git push origin feature/x",
    ] {
        let decision = ok(r.respond(
            burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
            &permission_params("run", json!({ "command": command })),
        ));
        assert_eq!(
            decision,
            json!({ "outcome": { "outcome": "selected", "optionId": "grant-once-token" } }),
            "should auto-approve: {command}"
        );
    }
}

#[test]
fn bootstrap_safety_floor_blocks_direct_project_wipe_in_argv_mode() {
    let dir = TempDir::new().unwrap();
    let root = std::fs::canonicalize(dir.path()).unwrap();
    let r = responder(&root);
    let decision = ok(r.respond(
        burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
        &permission_params("run", json!({ "argv": ["rm", "-rf", "."] })),
    ));
    assert_eq!(decision["outcome"]["outcome"], "cancelled");
}

#[test]
fn safety_floor_ignores_non_run_tools() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    // An `edit` tool whose payload mentions a scary string is not a run; it
    // must not be floor-denied (the floor is run-path-only).
    let decision = ok(r.respond(
        burin_tui_protocol::method::SESSION_REQUEST_PERMISSION,
        &permission_params(
            "edit",
            json!({ "path": "x", "content": "git reset --hard" }),
        ),
    ));
    assert_eq!(
        decision,
        json!({ "outcome": { "outcome": "selected", "optionId": "grant-once-token" } })
    );
}

#[test]
fn fs_and_terminal_methods_are_not_served_by_the_host_adapter() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    for (method, params) in [
        ("fs/read_text_file", json!({ "path": "x" })),
        ("fs/list_directory", json!({ "path": "." })),
        ("fs/write_text_file", json!({ "path": "x", "content": "y" })),
        ("terminal/create", json!({ "command": "ls" })),
    ] {
        assert!(matches!(
            r.respond(method, &params),
            HostResponse::Err {
                code: JSONRPC_METHOD_NOT_FOUND,
                ..
            }
        ));
    }
}

#[test]
fn unknown_top_level_method_is_method_not_found() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    match r.respond("totally/unknown", &json!({})) {
        HostResponse::Err { code, message } => {
            assert_eq!(code, JSONRPC_METHOD_NOT_FOUND);
            assert!(message.contains("totally/unknown"), "message: {message}");
        }
        other => panic!("expected Err, got {other:?}"),
    }
}
