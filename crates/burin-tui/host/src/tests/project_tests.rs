//! `project.*` builtin tests: per-directory metadata, peer presence, the
//! canonical project root, the file index, SKILL.md catalog, and MCP config.
//! Mirrors `project_builtins.rs` (#6591).

use std::path::{Path, PathBuf};

use burin_tui_protocol::{HostResponder, HostResponse, JSONRPC_INVALID_PARAMS};
use serde_json::{json, Value};
use tempfile::TempDir;

use super::{host_call, responder, EnvGuard};

// The `build_gotchas` learning loop round-trips through
// `project.metadata_set` / `project.metadata_get`. These tests pin the
// exact shape the pipeline writes (`{gotchas: [...]}`) and the hierarchical
// resolve it relies on (a gotcha set on `scala/` resurfaces under
// `scala/sub`), plus persistence across responder instances.
#[test]
fn metadata_round_trips_build_gotchas_with_hierarchical_resolve() {
    let dir = TempDir::new().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let r = responder(dir.path());

    let set = host_call(
        &r,
        "project.metadata_set",
        json!({
            "dir": "scala",
            "namespace": "build_gotchas",
            "value": { "gotchas": ["- Prefer scalatest-only deps"] }
        }),
    );
    assert_eq!(set, Value::Null);

    // (3) exact-dir get returns the stored gotchas.
    let got = host_call(
        &r,
        "project.metadata_get",
        json!({ "dir": "scala", "namespace": "build_gotchas" }),
    );
    assert_eq!(got, json!({ "gotchas": ["- Prefer scalatest-only deps"] }));

    // (4) hierarchical resolve: a descendant dir inherits the ancestor's
    // gotcha.
    let inherited = host_call(
        &r,
        "project.metadata_get",
        json!({ "dir": "scala/sub", "namespace": "build_gotchas" }),
    );
    assert_eq!(
        inherited,
        json!({ "gotchas": ["- Prefer scalatest-only deps"] })
    );

    // (5) an unrelated directory resolves to null.
    let other = host_call(
        &r,
        "project.metadata_get",
        json!({ "dir": "other", "namespace": "build_gotchas" }),
    );
    assert_eq!(other, Value::Null);

    // (6) persistence: a second responder over the same project root reads
    // the gotcha back off disk.
    let r2 = responder(dir.path());
    let persisted = host_call(
        &r2,
        "project.metadata_get",
        json!({ "dir": "scala/sub", "namespace": "build_gotchas" }),
    );
    assert_eq!(
        persisted,
        json!({ "gotchas": ["- Prefer scalatest-only deps"] })
    );
}

#[test]
fn metadata_get_without_namespace_returns_all_namespaces() {
    let dir = TempDir::new().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let r = responder(dir.path());

    host_call(
        &r,
        "project.metadata_set",
        json!({
            "dir": "scala",
            "namespace": "build_gotchas",
            "value": { "gotchas": ["g1"] }
        }),
    );
    host_call(
        &r,
        "project.metadata_set",
        json!({
            "dir": "scala",
            "namespace": "test",
            "value": { "framework": "scalatest" }
        }),
    );

    let all = host_call(&r, "project.metadata_get", json!({ "dir": "scala" }));
    assert_eq!(
        all,
        json!({
            "build_gotchas": { "gotchas": ["g1"] },
            "test": { "framework": "scalatest" }
        })
    );

    // Absent directory with no namespace still resolves to null.
    let none = host_call(&r, "project.metadata_get", json!({ "dir": "nope" }));
    assert_eq!(none, Value::Null);
}

#[test]
fn metadata_set_merges_fields_and_removes_null_fields_like_the_ide() {
    let dir = TempDir::new().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let r = responder(dir.path());
    for value in [
        json!({"languageServers": [{"languageId": "vendor", "command": "vendor-lsp", "fileExtensions": ["vendor"]}]}),
        json!({"manifestDigest": "sha256:abc"}),
    ] {
        host_call(
            &r,
            "project.metadata_set",
            json!({"dir": "packages/vendor", "namespace": "toolchain", "value": value}),
        );
    }
    assert_eq!(
        host_call(
            &r,
            "project.metadata_get",
            json!({"dir": "packages/vendor", "namespace": "toolchain"}),
        ),
        json!({
            "languageServers": [{"languageId": "vendor", "command": "vendor-lsp", "fileExtensions": ["vendor"]}],
            "manifestDigest": "sha256:abc"
        })
    );

    host_call(
        &r,
        "project.metadata_set",
        json!({"dir": "packages/vendor", "namespace": "toolchain", "value": {"manifestDigest": null}}),
    );
    assert_eq!(
        host_call(
            &r,
            "project.metadata_get",
            json!({"dir": "packages/vendor", "namespace": "toolchain"}),
        ),
        json!({
            "languageServers": [{"languageId": "vendor", "command": "vendor-lsp", "fileExtensions": ["vendor"]}]
        })
    );
}

// `project.peer_presence` is the concurrent-agent coordination capability.
// A claim with no live peer proceeds and publishes a lease; a second claim
// from a DISTINCT session that overlaps the first's hot paths sees the peer.
#[test]
fn peer_presence_claim_proceeds_and_lists_peer() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());

    let first = host_call(
        &r,
        "project.peer_presence",
        json!({
            "op": "claim",
            "session_id": "agent-a",
            "surface": "headless",
            "hot_paths": ["src/foo/**"],
        }),
    );
    assert_eq!(first["verdict"], "proceed");

    // A second session reading peers sees agent-a as live.
    let peers = host_call(
        &r,
        "project.peer_presence",
        json!({ "op": "peers", "session_id": "agent-b" }),
    );
    let arr = peers["peers"].as_array().expect("peers array");
    assert_eq!(arr.len(), 1);
    assert_eq!(arr[0]["sessionId"], "agent-a");
}

/// A claim must leave something refreshing the lease for the rest of the run.
///
/// The start-gate writes a lease once and the pipeline has no wall-clock timer,
/// so before bc#6497 the lease went stale after
/// `presence_lease::STALE_AFTER_SECS` and a scanning peer pruned it — roughly
/// thirty seconds into a run whose boot alone takes 30-40s. This asserts the
/// wiring at the host seam (claim -> keeper) rather than the keeper in
/// isolation: it backdates the lease past the staleness window and requires the
/// host to bring it back, which only happens if the claim actually started one.
#[test]
fn peer_presence_claim_keeps_the_lease_fresh() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());

    let claim = host_call(
        &r,
        "project.peer_presence",
        json!({
            "op": "claim",
            "session_id": "agent-keepalive",
            "surface": "headless",
            "hot_paths": ["src/foo/**"],
        }),
    );
    assert_eq!(claim["verdict"], "proceed");

    let lease_path = std::fs::canonicalize(dir.path())
        .unwrap()
        .join(".burin/agents/agent-keepalive.presence.json");
    let mut lease: Value = serde_json::from_slice(&std::fs::read(&lease_path).unwrap()).unwrap();
    let stale_at = lease["heartbeatAt"].as_u64().unwrap() - 120;
    lease["heartbeatAt"] = json!(stale_at);
    std::fs::write(&lease_path, serde_json::to_vec(&lease).unwrap()).unwrap();

    let recovered = (0..100).any(|_| {
        std::thread::sleep(std::time::Duration::from_millis(200));
        serde_json::from_slice::<Value>(&std::fs::read(&lease_path).unwrap())
            .ok()
            .and_then(|value| value["heartbeatAt"].as_u64())
            .is_some_and(|beat| beat > stale_at)
    });
    assert!(
        recovered,
        "the claim must leave a keeper refreshing the lease; it went stale and stayed stale"
    );
}

#[test]
fn peer_presence_missing_op_defaults_to_read_only_scan() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    // An omitted operation defaults to the non-mutating peer scan.
    let out = host_call(
        &r,
        "project.peer_presence",
        json!({ "session_id": "agent-x" }),
    );
    assert_eq!(out["peers"], json!([]));
}

#[test]
fn metadata_set_bare_string_stores_under_namespace_key() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());

    host_call(
        &r,
        "project.metadata_set",
        json!({ "dir": ".", "namespace": "note", "value": "hello" }),
    );
    let held = host_call(
        &r,
        "project.metadata_get",
        json!({ "dir": ".", "namespace": "note" }),
    );
    assert_eq!(held, Value::Null, "saved notes wait for trust");

    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let got = host_call(
        &r,
        "project.metadata_get",
        json!({ "dir": ".", "namespace": "note" }),
    );
    assert_eq!(got, json!({ "note": "hello" }));
}

#[test]
fn metadata_set_rejects_missing_namespace_instead_of_writing_an_empty_key() {
    let dir = TempDir::new().unwrap();
    let response = responder(dir.path()).respond(
        "host/call",
        &json!({
            "name": "project.metadata_set",
            "args": {"dir": ".", "value": {"owner": "burin"}}
        }),
    );

    assert!(matches!(
        response,
        HostResponse::Err {
            code: JSONRPC_INVALID_PARAMS,
            ..
        }
    ));
    assert!(!dir.path().join(".harn/metadata/_/entries.json").exists());
}

#[test]
fn metadata_get_surfaces_malformed_state_as_a_host_error() {
    let dir = TempDir::new().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let shard = dir.path().join(".harn/metadata/facts/entries.json");
    std::fs::create_dir_all(shard.parent().unwrap()).unwrap();
    std::fs::write(shard, b"not json").unwrap();

    let response = responder(dir.path()).respond(
        "host/call",
        &json!({
            "name": "project.metadata_get",
            "args": {"dir": "src", "namespace": "facts"}
        }),
    );

    assert!(matches!(response, HostResponse::Err { code: -32603, .. }));
}

#[test]
fn metadata_set_shadows_ancestor_at_most_specific_dir() {
    let dir = TempDir::new().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let r = responder(dir.path());

    host_call(
        &r,
        "project.metadata_set",
        json!({
            "dir": "scala",
            "namespace": "build_gotchas",
            "value": { "gotchas": ["ancestor"], "source": "scan" }
        }),
    );
    host_call(
        &r,
        "project.metadata_set",
        json!({
            "dir": "scala/sub",
            "namespace": "build_gotchas",
            "value": { "gotchas": ["descendant"] }
        }),
    );

    // Most-specific-wins: the descendant's own value shadows the ancestor.
    let got = host_call(
        &r,
        "project.metadata_get",
        json!({ "dir": "scala/sub", "namespace": "build_gotchas" }),
    );
    assert_eq!(got, json!({ "gotchas": ["descendant"], "source": "scan" }));

    // The ancestor dir still sees its own value.
    let ancestor = host_call(
        &r,
        "project.metadata_get",
        json!({ "dir": "scala", "namespace": "build_gotchas" }),
    );
    assert_eq!(
        ancestor,
        json!({ "gotchas": ["ancestor"], "source": "scan" })
    );
}

#[test]
fn project_root_returns_the_canonical_root() {
    let dir = TempDir::new().unwrap();
    let r = responder(dir.path());
    let root = host_call(&r, "workspace.project_root", json!({}));
    let returned = PathBuf::from(root.as_str().unwrap());
    let expected = std::fs::canonicalize(dir.path()).unwrap();
    assert_eq!(returned, expected);
}

#[test]
fn project_file_index_is_relative_sorted_and_gitignore_aware() {
    let dir = TempDir::new().unwrap();
    std::fs::create_dir_all(dir.path().join("src")).unwrap();
    std::fs::create_dir_all(dir.path().join("ignored")).unwrap();
    std::fs::write(
        dir.path().join("src/root.zig"),
        "pub const parser = @import(\"parser.zig\");\n",
    )
    .unwrap();
    std::fs::write(
        dir.path().join("src/parser.zig"),
        "pub const Parser = struct {};\n",
    )
    .unwrap();
    std::fs::write(dir.path().join("ignored/generated.zig"), "unreachable\n").unwrap();
    std::fs::write(dir.path().join(".gitignore"), "ignored/\n").unwrap();

    let r = responder(dir.path());
    let entries = host_call(&r, "project.file_index", json!({}));
    assert_eq!(
        entries,
        json!([
            { "path": "src/parser.zig" },
            { "path": "src/root.zig" }
        ])
    );
    assert!(entries.as_array().unwrap().iter().all(|entry| {
        entry["path"]
            .as_str()
            .is_some_and(|path| !Path::new(path).is_absolute())
    }));
}

#[test]
fn project_skills_returns_the_resolved_skill_catalog() {
    let dir = TempDir::new().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let skill_dir = dir.path().join(".burin").join("skills").join("ship");
    std::fs::create_dir_all(&skill_dir).unwrap();
    std::fs::write(
        skill_dir.join("SKILL.md"),
        "---\nname: ship\ndescription: Ship carefully.\nlicense: MIT\ncompatibility: [opencode, claude-code]\nmetadata:\n  short-description: Release ops\n  priority: 2\nwhen-to-use: User says deploy.\nallowed-tools: [run, edit]\npaths: [deploy.toml, scripts/release.*]\nuser-invocable: false\ndisable-model-invocation: true\n---\n# Ship\n\nRelease checklist.",
    )
    .unwrap();
    // A second skill that binds an MCP server via frontmatter.
    let mcp_skill_dir = dir.path().join(".burin").join("skills").join("debug");
    std::fs::create_dir_all(&mcp_skill_dir).unwrap();
    std::fs::write(
        mcp_skill_dir.join("SKILL.md"),
        "---\nname: debug\ndescription: Debug evals.\nmcp: [harness-debugger]\nrequires-mcp: [harness-debugger]\nallowed-tools: [harness-debugger__list_runs]\n---\n# Debug\n\nUse the debugger.",
    )
    .unwrap();
    let r = responder(dir.path());

    let skills = host_call(&r, "project.skills", json!({}));
    let entries = skills.as_array().expect("skills array");
    let entry = entries
        .iter()
        .find(|entry| entry["name"] == json!("ship"))
        .expect("ship skill");
    assert_eq!(entry["id"], json!("burin-project:ship"));
    assert_eq!(entry["description"], json!("Ship carefully."));
    assert_eq!(entry["license"], json!("MIT"));
    assert_eq!(entry["compatibility"], json!(["opencode", "claude-code"]));
    assert_eq!(entry["metadata"]["short-description"], json!("Release ops"));
    assert_eq!(entry["metadata"]["priority"], json!(2));
    assert_eq!(entry["when_to_use"], json!("User says deploy."));
    assert_eq!(entry["body"], json!("# Ship\n\nRelease checklist."));
    assert_eq!(entry["allowed_tools"], json!(["run", "edit"]));
    assert_eq!(entry["paths"], json!(["deploy.toml", "scripts/release.*"]));
    assert_eq!(entry["user_invocable"], json!(false));
    assert_eq!(entry["disable_model_invocation"], json!(true));
    assert!(entry["skill_dir"]
        .as_str()
        .unwrap()
        .ends_with("skills/ship"));
    // A skill without MCP frontmatter omits the keys entirely.
    assert!(entry.get("mcp").is_none());
    assert!(entry.get("requires_mcp").is_none());

    let mcp_entry = entries
        .iter()
        .find(|entry| entry["name"] == json!("debug"))
        .expect("debug skill");
    assert_eq!(mcp_entry["mcp"], json!(["harness-debugger"]));
    assert_eq!(mcp_entry["requires_mcp"], json!(["harness-debugger"]));
    assert_eq!(
        mcp_entry["allowed_tools"],
        json!(["harness-debugger__list_runs"])
    );
}

#[test]
fn project_mcp_config_returns_harn_runtime_specs() {
    let dir = TempDir::new().unwrap();
    let env = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
    let config_dir = dir.path().join("config");
    env.set("BURIN_TUI_CONFIG_DIR", &config_dir);
    std::fs::create_dir_all(&config_dir).unwrap();
    std::fs::write(
        config_dir.join("mcp.json"),
        r#"{
          "mcpServers": {
            "docs": {
              "transport": "streamable-http",
              "url": "https://global.example/mcp"
            }
          }
        }"#,
    )
    .unwrap();
    let project = dir.path().join("project");
    std::fs::create_dir_all(project.join(".burin")).unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
    std::fs::write(
        project.join(".burin").join("mcp.json"),
        r#"{
          "mcpServers": {
            "docs": {
              "transport": "http",
              "url": "https://project.example/mcp",
              "protocolVersion": "2025-03-26"
            }
          }
        }"#,
    )
    .unwrap();
    let r = responder(&project);

    let configs = host_call(&r, "project.mcp_config", json!({}));
    let servers = configs.as_array().expect("mcp config returns array");
    assert_eq!(servers.len(), 1);
    assert_eq!(servers[0]["name"], json!("docs"));
    assert_eq!(servers[0]["lazy"], json!(true));
    assert_eq!(servers[0]["transport"], json!("http"));
    assert_eq!(servers[0]["url"], json!("https://project.example/mcp"));
    assert_eq!(servers[0]["protocol_version"], json!("2025-03-26"));
}

#[test]
fn project_mcp_stdio_config_is_anchored_to_project_root() {
    let dir = TempDir::new().unwrap();
    let env = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_TUI_CONFIG_DIR"]);
    let config_dir = dir.path().join("config");
    env.set("BURIN_TUI_CONFIG_DIR", &config_dir);
    std::fs::create_dir_all(&config_dir).unwrap();
    let project = dir.path().join("project");
    std::fs::create_dir_all(project.join(".burin")).unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
    std::fs::write(
        project.join(".burin").join("mcp.json"),
        r#"{"mcpServers":{"repo-tools":{"command":"python3","args":[".burin/tools/server.py"]}}}"#,
    )
    .unwrap();
    let r = responder(&project);

    let configs = host_call(&r, "project.mcp_config", json!({}));
    let server = configs
        .as_array()
        .and_then(|servers| servers.first())
        .expect("one stdio server");
    assert_eq!(server["command"], json!("python3"));
    assert_eq!(server["args"], json!([".burin/tools/server.py"]));
    assert_eq!(
        server["cwd"],
        json!(project.canonicalize().unwrap().to_str().unwrap())
    );
}

#[test]
fn project_skills_can_be_disabled_for_the_session() {
    let dir = TempDir::new().unwrap();
    let skill_dir = dir.path().join(".burin").join("skills").join("ship");
    std::fs::create_dir_all(&skill_dir).unwrap();
    std::fs::write(skill_dir.join("SKILL.md"), "---\nname: ship\n---\nShip.").unwrap();
    let r = responder(dir.path());

    assert!(!host_call(&r, "project.skills", json!({}))
        .as_array()
        .unwrap()
        .is_empty());
    let controls = r.session_controls();
    controls.set_project_skills_enabled(false);
    assert_eq!(host_call(&r, "project.skills", json!({})), json!([]));
    controls.set_project_skills_enabled(true);
    assert!(!host_call(&r, "project.skills", json!({}))
        .as_array()
        .unwrap()
        .is_empty());
}
