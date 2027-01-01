//! Optional Swift workspace-daemon state and the runtime facts built from it.
//!
//! Readiness, diagnostics, `/context` readiness text, and the `/lsp` status
//! notice all read the same daemon state/log files every Burin surface uses.
//! These are editor/product FACTS that ride along as pipeline input; they are
//! not part of driving `harn`, which is why they live beside that driver
//! rather than inside it.

use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::Duration;

use serde_json::{json, Map, Value};

use crate::json::bool_field;
use crate::model_catalog::ProviderCatalog;
use crate::{mcp_config, provider_env};

/// Build the host-collected diagnostics snapshot expected by the health
/// pipelines. Keep this catalog-filtered so `BURIN_PIPELINE_INPUT_JSON` carries
/// only provider/MCP facts the pipelines can actually consume.
pub fn runtime_diagnostics_input(project_root: &str) -> Map<String, Value> {
    let (runtime_keys, credential_keys) = provider_runtime_env_keys(project_root);
    let mut input = Map::new();
    input.insert(
        "env".to_string(),
        Value::Object(process_env_diagnostics_snapshot(
            &runtime_keys,
            &credential_keys,
        )),
    );
    input.insert(
        "dotenv".to_string(),
        Value::Object(provider_env::dotenv_diagnostics_snapshot(
            project_root,
            &runtime_keys,
            &credential_keys,
        )),
    );
    // Same key set the snapshot above resolved from, so the path names the
    // file those values actually came from.
    if let Some(path) = provider_env::dotenv_diagnostics_path(project_root, &runtime_keys) {
        input.insert(
            "dotenv_path".to_string(),
            Value::String(path.to_string_lossy().into_owned()),
        );
    }
    input.insert("mcp_paths".to_string(), mcp_paths(project_root));
    input
}

fn provider_runtime_env_keys(project_root: &str) -> (BTreeSet<String>, BTreeSet<String>) {
    if let Some(catalog) = ProviderCatalog::load_for_project(project_root) {
        return (
            provider_env::catalog_runtime_env_keys(&catalog),
            provider_env::catalog_credential_env_keys(&catalog),
        );
    }
    (BTreeSet::new(), BTreeSet::new())
}

fn process_env_diagnostics_snapshot(
    keys: &BTreeSet<String>,
    credential_keys: &BTreeSet<String>,
) -> Map<String, Value> {
    let mut snapshot = Map::new();
    for key in keys {
        if let Ok(value) = std::env::var(key) {
            if !value.is_empty() && !has_forbidden_secret_control_chars(&value) {
                let diagnostic = if credential_keys.contains(key) {
                    Value::Bool(true)
                } else {
                    Value::String(value)
                };
                snapshot.insert(key.clone(), diagnostic);
            }
        }
    }
    snapshot
}

fn has_forbidden_secret_control_chars(value: &str) -> bool {
    value.contains('\0') || value.contains('\n') || value.contains('\r')
}

fn mcp_paths(project_root: &str) -> Value {
    let mut paths = Vec::new();
    if let Ok(path) = mcp_config::user_mcp_config_path() {
        paths.push(Value::String(path.to_string_lossy().to_string()));
    }
    paths.push(Value::String(
        mcp_config::project_mcp_config_path(project_root)
            .to_string_lossy()
            .to_string(),
    ));
    Value::Array(paths)
}

fn degraded_capabilities() -> Value {
    json!([
        "daemon-backed project intake readiness",
        "daemon metadata summary",
        "daemon LSP warmup/status"
    ])
}

fn daemon_dir(project_root: &str) -> PathBuf {
    Path::new(project_root).join(".burin").join("daemon")
}

fn daemon_log_path(project_root: &str) -> PathBuf {
    daemon_dir(project_root).join("daemon.log")
}

fn daemon_state_path(project_root: &str) -> PathBuf {
    daemon_dir(project_root).join("state.json")
}

/// Return a structured snapshot of the optional Swift workspace daemon state.
///
/// The Rust TUI reports readiness by inspecting the state/log files that every
/// Burin surface uses. Harn pipelines receive this as
/// `pipeline_input.workspace_service`.
pub fn workspace_service_status(project_root: &str) -> Value {
    let log_path = daemon_log_path(project_root);
    let state_path = daemon_state_path(project_root);
    let base = |state: &str, reason: &str| {
        json!({
            "ready": false,
            "reachable": false,
            "state": state,
            "reason": reason,
            "degraded": true,
            "degraded_capabilities": degraded_capabilities(),
            "state_path": state_path.to_string_lossy(),
            "log_path": log_path.to_string_lossy(),
            "log_excerpt": daemon_log_excerpt(project_root, 80),
        })
    };

    let raw_state = match std::fs::read_to_string(&state_path) {
        Ok(text) => text,
        Err(_) => {
            return base(
                "not_running",
                "no daemon state file exists for this project",
            )
        }
    };
    let parsed: Value = match serde_json::from_str(&raw_state) {
        Ok(value) => value,
        Err(err) => {
            return json!({
                "ready": false,
                "reachable": false,
                "state": "invalid_state",
                "reason": format!("daemon state file is not valid JSON: {err}"),
                "degraded": true,
                "degraded_capabilities": degraded_capabilities(),
                "state_path": state_path.to_string_lossy(),
                "log_path": log_path.to_string_lossy(),
                "log_excerpt": daemon_log_excerpt(project_root, 80),
            })
        }
    };
    let pid = parsed.get("pid").and_then(Value::as_i64).unwrap_or(0);
    if pid <= 0 || !process_is_alive(pid) {
        return json!({
            "ready": false,
            "reachable": false,
            "state": "stale_state",
            "reason": "daemon state exists but the recorded process is not alive",
            "degraded": true,
            "degraded_capabilities": degraded_capabilities(),
            "pid": pid,
            "project_root": parsed.get("projectRoot").cloned().unwrap_or_else(|| json!(project_root)),
            "socket_path": parsed.get("socketPath").cloned().unwrap_or(Value::Null),
            "languages": parsed.get("languages").cloned().unwrap_or_else(|| json!([])),
            "state_path": state_path.to_string_lossy(),
            "log_path": log_path.to_string_lossy(),
            "log_excerpt": daemon_log_excerpt(project_root, 80),
        });
    }

    let socket_path = parsed
        .get("socketPath")
        .and_then(Value::as_str)
        .unwrap_or_default();
    let status_payload = workspace_service_status_payload(socket_path);
    if status_payload.is_none() {
        return json!({
            "ready": false,
            "reachable": false,
            "state": "unreachable",
            "reason": "daemon process exists but did not answer status",
            "degraded": true,
            "degraded_capabilities": degraded_capabilities(),
            "pid": pid,
            "project_root": parsed.get("projectRoot").cloned().unwrap_or_else(|| json!(project_root)),
            "socket_path": socket_path,
            "languages": parsed.get("languages").cloned().unwrap_or_else(|| json!([])),
            "state_path": state_path.to_string_lossy(),
            "log_path": log_path.to_string_lossy(),
            "log_excerpt": daemon_log_excerpt(project_root, 80),
        });
    }
    let status_payload = status_payload.expect("checked is_some");

    json!({
        "ready": true,
        "reachable": true,
        "state": "ready",
        "reason": "daemon answered status",
        "degraded": false,
        "degraded_capabilities": [],
        "pid": status_payload.get("pid").cloned().unwrap_or_else(|| json!(pid)),
        "project_root": parsed.get("projectRoot").cloned().unwrap_or_else(|| json!(project_root)),
        "socket_path": socket_path,
        "languages": status_payload
            .get("languages")
            .cloned()
            .or_else(|| parsed.get("languages").cloned())
            .unwrap_or_else(|| json!([])),
        "files": status_payload.get("files").cloned().unwrap_or(Value::Null),
        "symbols": status_payload.get("symbols").cloned().unwrap_or(Value::Null),
        "lsp_issues": status_payload
            .get("lsp_issues")
            .cloned()
            .unwrap_or_else(|| json!([])),
        "state_path": state_path.to_string_lossy(),
        "log_path": log_path.to_string_lossy(),
    })
}

/// Build the context-readiness payload that `knowledge/context.harn` expects.
///
/// The original Swift caller populated `compact_text` and `readiness_json`
/// before invoking the pipeline. The Rust headless and interactive TUI paths
/// both use this helper so `/context` never degenerates into an empty pipeline
/// result when the optional workspace service is unavailable.
pub fn context_pipeline_input(project_root: &str) -> Map<String, Value> {
    let workspace_service = workspace_service_status(project_root);
    let readiness = json!({
        "project_root": project_root,
        "workspace_service": workspace_service.clone(),
    });
    let compact_text = render_context_readiness_text(project_root, &workspace_service);

    let mut extra = Map::new();
    extra.insert("compact_text".to_string(), Value::String(compact_text));
    extra.insert(
        "readiness_json".to_string(),
        Value::String(readiness.to_string()),
    );
    extra
}

fn render_context_readiness_text(project_root: &str, workspace_service: &Value) -> String {
    let state = workspace_service
        .get("state")
        .and_then(Value::as_str)
        .unwrap_or("unknown");
    let reason = workspace_service
        .get("reason")
        .and_then(Value::as_str)
        .unwrap_or(crate::localization::translate(
            "no readiness reason reported",
        ));
    let ready = bool_field(workspace_service, "ready");
    let mut lines = vec![
        crate::localization::translate("Context readiness").to_string(),
        localized_format!("project: {project_root}", project_root = project_root),
        localized_format!(
            "workspace service: {} ({state})",
            if ready {
                crate::localization::translate("ready")
            } else {
                crate::localization::translate("degraded")
            },
            state = state
        ),
        localized_format!("reason: {reason}", reason = reason),
    ];
    if let Some(languages) = workspace_service.get("languages").and_then(Value::as_array) {
        let names = languages
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>();
        if !names.is_empty() {
            lines.push(localized_format!("languages: {}", names.join(", ")));
        }
    }
    if let Some(capabilities) = workspace_service
        .get("degraded_capabilities")
        .and_then(Value::as_array)
    {
        let labels = capabilities
            .iter()
            .filter_map(Value::as_str)
            .collect::<Vec<_>>();
        if !labels.is_empty() {
            lines.push(localized_format!(
                "degraded capabilities: {}",
                labels.join(", ")
            ));
        }
    }
    lines.join("\n")
}

/// Render the interactive `/lsp` status notice from the shared workspace daemon
/// status reader.
pub fn render_lsp_status(project_root: &str) -> String {
    let workspace_service = workspace_service_status(project_root);
    render_lsp_status_from_workspace(&workspace_service)
}

pub fn render_lsp_status_from_workspace(workspace_service: &Value) -> String {
    let state = workspace_service
        .get("state")
        .and_then(Value::as_str)
        .unwrap_or("unknown");
    let reason = workspace_service
        .get("reason")
        .and_then(Value::as_str)
        .unwrap_or(crate::localization::translate(
            "no readiness reason reported",
        ));
    let ready = bool_field(workspace_service, "ready");
    let mut lines = vec![
        crate::localization::translate("LSP status").to_string(),
        localized_format!(
            "workspace service: {} ({state})",
            if ready {
                crate::localization::translate("ready")
            } else {
                crate::localization::translate("degraded")
            },
            state = state
        ),
        localized_format!("reason: {reason}", reason = reason),
    ];

    let languages = string_array(workspace_service.get("languages"));
    if ready {
        lines.push(if languages.is_empty() {
            crate::localization::translate("servers: none active").to_string()
        } else {
            localized_format!("servers: {}", languages.join(", "))
        });
    } else if !languages.is_empty() {
        lines.push(localized_format!(
            "last known servers: {}",
            languages.join(", ")
        ));
    }

    if let Some(files) = workspace_service.get("files").and_then(Value::as_i64) {
        lines.push(localized_format!("indexed files: {files}", files = files));
    }
    if let Some(symbols) = workspace_service.get("symbols").and_then(Value::as_i64) {
        lines.push(localized_format!("symbols: {symbols}", symbols = symbols));
    }

    let issues = string_array(workspace_service.get("lsp_issues"));
    if ready && issues.is_empty() {
        lines.push(crate::localization::translate("issues: none").to_string());
    } else if !issues.is_empty() {
        lines.push(crate::localization::translate("issues:").to_string());
        lines.extend(issues.into_iter().map(|issue| format!("- {issue}")));
    }

    if let Some(path) = workspace_service.get("state_path").and_then(Value::as_str) {
        lines.push(localized_format!("state: {path}", path = path));
    }
    if let Some(path) = workspace_service.get("log_path").and_then(Value::as_str) {
        lines.push(localized_format!("logs: {path}", path = path));
    }
    lines.join("\n")
}

fn string_array(value: Option<&Value>) -> Vec<String> {
    value
        .and_then(Value::as_array)
        .map(|items| {
            items
                .iter()
                .filter_map(Value::as_str)
                .map(str::to_string)
                .collect::<Vec<_>>()
        })
        .unwrap_or_default()
}

pub fn daemon_log_excerpt(project_root: &str, max_lines: usize) -> Option<String> {
    let text = std::fs::read_to_string(daemon_log_path(project_root)).ok()?;
    let lines: Vec<&str> = text.lines().collect();
    let start = lines.len().saturating_sub(max_lines);
    let excerpt = lines[start..].join("\n");
    if excerpt.trim().is_empty() {
        None
    } else {
        Some(excerpt)
    }
}

#[cfg(unix)]
fn process_is_alive(pid: i64) -> bool {
    Command::new("kill")
        .arg("-0")
        .arg(pid.to_string())
        .status()
        .map(|status| status.success())
        .unwrap_or(false)
}

#[cfg(not(unix))]
fn process_is_alive(_pid: i64) -> bool {
    false
}

#[cfg(unix)]
fn workspace_service_status_payload(socket_path: &str) -> Option<Value> {
    if socket_path.is_empty() {
        return None;
    }
    use std::os::unix::net::UnixStream;

    let Ok(mut stream) = UnixStream::connect(socket_path) else {
        return None;
    };
    let _ = stream.set_read_timeout(Some(Duration::from_secs(2)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
    if writeln!(
        stream,
        r#"{{"id":"rust-workspace-status","method":"status"}}"#
    )
    .is_err()
    {
        return None;
    }
    let mut response = String::new();
    if BufReader::new(stream).read_line(&mut response).is_err() {
        return None;
    }
    let Ok(value) = serde_json::from_str::<Value>(&response) else {
        return None;
    };
    if value.get("error").and_then(Value::as_str).is_some() {
        return None;
    }
    value.get("result").cloned().filter(Value::is_object)
}

#[cfg(not(unix))]
fn workspace_service_status_payload(_socket_path: &str) -> Option<Value> {
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::harn_driver::test_support::{temp_project, write_provider_catalog};
    use crate::test_env::EnvGuard;

    #[test]
    fn runtime_diagnostics_input_omits_the_dotenv_path_when_no_file_supplied_a_key() {
        let project = temp_project("runtime-diagnostics-no-dotenv");
        write_provider_catalog(&project, &["BURIN_TUI_TEST_ABSENT_KEY"], None);

        let input = runtime_diagnostics_input(project.to_str().expect("utf8 project"));

        // No file was read, so no file is named. An empty string here would
        // read downstream as a path that exists.
        assert!(input.get("dotenv_path").is_none());

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn runtime_diagnostics_redacts_independent_sdk_inputs_from_both_sources() {
        let env = EnvGuard::new(&["FIXTURE_SDK_ENV_TOKEN", "FIXTURE_SDK_DOTENV_PROFILE"]);
        env.set("FIXTURE_SDK_ENV_TOKEN", "fixture-sdk-secret-must-not-leak");
        let project = temp_project("runtime-diagnostics-sdk");
        crate::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
        crate::model_catalog::model_catalog_test_fixtures::write_fixture_catalog(
            &crate::paths::project_provider_catalog_path(&project),
            &json!({
                "providers": [{
                    "id": "fixture_sdk", "display_name": "Fixture SDK", "classification": "hosted",
                    "endpoint": { "base_url": "https://example.test/v1", "chat_endpoint": "/chat/completions" },
                    "auth": { "style": "fixture_sdk", "env": [], "required": true,
                        "credential_env": ["FIXTURE_SDK_ENV_TOKEN", "FIXTURE_SDK_DOTENV_PROFILE"] }
                }],
                "models": [], "aliases": [], "variants": [], "families": [], "qc_defaults": {}
            }).to_string(),
        );
        std::fs::write(
            project.join(".env"),
            "FIXTURE_SDK_DOTENV_PROFILE=fixture-sdk-profile-must-not-leak\n",
        )
        .expect("write SDK dotenv");
        let input = runtime_diagnostics_input(project.to_str().expect("utf8 project"));
        assert_eq!(input["env"]["FIXTURE_SDK_ENV_TOKEN"], json!(true));
        assert_eq!(input["dotenv"]["FIXTURE_SDK_DOTENV_PROFILE"], json!(true));
        assert_eq!(
            input["dotenv_path"],
            json!(project.join(".env").to_string_lossy())
        );
        let serialized = serde_json::to_string(&input).unwrap();
        assert!(!serialized.contains("fixture-sdk-secret-must-not-leak"));
        assert!(!serialized.contains("fixture-sdk-profile-must-not-leak"));
        std::fs::remove_dir_all(project).expect("remove exact SDK fixture project");
    }

    #[test]
    fn runtime_diagnostics_input_uses_catalog_filtered_env_and_dotenv() {
        let _env = EnvGuard::new(&[
            "BURIN_TUI_TEST_API_KEY",
            "BURIN_TUI_TEST_DOTENV_KEY",
            "BURIN_TUI_TEST_BAD_NEWLINE_KEY",
            "BURIN_TUI_TEST_BASE_URL",
            "UNRELATED_API_KEY",
        ]);
        std::env::set_var("BURIN_TUI_TEST_API_KEY", "env-secret");
        std::env::set_var("BURIN_TUI_TEST_BASE_URL", "https://override.test/v1");
        std::env::set_var("UNRELATED_API_KEY", "must-not-leak");

        let project = temp_project("runtime-diagnostics");
        write_provider_catalog(
            &project,
            &[
                "BURIN_TUI_TEST_API_KEY",
                "BURIN_TUI_TEST_DOTENV_KEY",
                "BURIN_TUI_TEST_BAD_NEWLINE_KEY",
            ],
            Some("BURIN_TUI_TEST_BASE_URL"),
        );
        std::fs::write(
            project.join(".env"),
            r#"
UNRELATED_API_KEY=dotenv-must-not-leak
export BURIN_TUI_TEST_DOTENV_KEY="dot-secret"
BURIN_TUI_TEST_BAD_NEWLINE_KEY="bad\nsecret"
BURIN_TUI_TEST_BASE_URL=https://dotenv-override.test/v1
"#,
        )
        .expect("write dotenv");

        let input = runtime_diagnostics_input(project.to_str().expect("utf8 project"));
        assert_eq!(input["env"]["BURIN_TUI_TEST_API_KEY"], json!(true));
        assert_eq!(
            input["env"]["BURIN_TUI_TEST_BASE_URL"],
            json!("https://override.test/v1")
        );
        assert!(input["env"].get("UNRELATED_API_KEY").is_none());
        assert_eq!(input["dotenv"]["BURIN_TUI_TEST_DOTENV_KEY"], json!(true));
        assert_eq!(
            input["dotenv"]["BURIN_TUI_TEST_BASE_URL"],
            json!("https://dotenv-override.test/v1")
        );
        assert!(input["dotenv"]
            .get("BURIN_TUI_TEST_BAD_NEWLINE_KEY")
            .is_none());
        assert!(input["dotenv"].get("UNRELATED_API_KEY").is_none());
        // The label ".env" cannot tell a project file from the user fallback,
        // so the snapshot names the file its values were actually read from.
        assert_eq!(
            input["dotenv_path"],
            json!(project.join(".env").to_string_lossy().into_owned())
        );
        let mcp_paths = input["mcp_paths"].as_array().expect("mcp paths");
        assert!(mcp_paths.iter().any(|path| path
            .as_str()
            .is_some_and(|path| path.ends_with(".burin/mcp.json"))));

        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn context_pipeline_input_populates_render_payload() {
        let project = temp_project("context-input");
        let extra = context_pipeline_input(&project.to_string_lossy());
        let compact_text = extra["compact_text"].as_str().expect("compact text");
        assert!(compact_text.contains("Context readiness"));
        assert!(compact_text.contains("workspace service: degraded"));

        let readiness: Value =
            serde_json::from_str(extra["readiness_json"].as_str().expect("readiness json"))
                .expect("readiness parses");
        assert_eq!(readiness["project_root"], json!(project.to_string_lossy()));
        assert_eq!(
            readiness["workspace_service"]["state"],
            json!("not_running")
        );

        let _ = std::fs::remove_dir_all(project);
    }

    #[cfg(unix)]
    #[test]
    fn workspace_service_status_ready_when_socket_answers_status() {
        use std::os::unix::net::UnixListener;

        let project = temp_project("workspace-ready");
        let daemon = project.join(".burin").join("daemon");
        std::fs::create_dir_all(&daemon).expect("mkdir daemon");
        // The daemon names a short /tmp socket in its state file, as the
        // product daemon does. One beside the temp project overruns the
        // 103-byte socket ceiling under a CI runner's long TMPDIR (#9290).
        let socket_path = std::path::PathBuf::from(format!(
            "/tmp/burin-ws-test-{}-{}.sock",
            std::process::id(),
            line!()
        ));
        let _ = std::fs::remove_file(&socket_path);
        let listener = UnixListener::bind(&socket_path).expect("bind unix socket");
        let handle = std::thread::spawn(move || {
            let (mut stream, _) = listener.accept().expect("accept status");
            let mut request = String::new();
            BufReader::new(stream.try_clone().expect("clone stream"))
                .read_line(&mut request)
                .expect("read status");
            assert!(
                request.contains(r#""method":"status""#),
                "request: {request}"
            );
            writeln!(
                stream,
                r#"{{"id":"rust-workspace-status","result":{{"pid":123,"languages":["python","rust"],"files":42,"symbols":300,"lsp_issues":["rust: rust-analyzer missing"]}}}}"#
            )
            .expect("write status");
        });
        std::fs::write(
            daemon.join("state.json"),
            json!({
                "pid": std::process::id(),
                "projectRoot": project.to_string_lossy(),
                "socketPath": socket_path.to_string_lossy(),
                "languages": ["python"],
            })
            .to_string(),
        )
        .expect("write state");

        let status = workspace_service_status(project.to_str().expect("utf8 project"));
        assert_eq!(status["ready"], json!(true));
        assert_eq!(status["reachable"], json!(true));
        assert_eq!(status["state"], json!("ready"));
        assert_eq!(status["reason"], json!("daemon answered status"));
        assert_eq!(status["languages"], json!(["python", "rust"]));
        assert_eq!(status["files"], json!(42));
        assert_eq!(status["symbols"], json!(300));
        assert_eq!(status["lsp_issues"], json!(["rust: rust-analyzer missing"]));

        let notice = render_lsp_status_from_workspace(&status);
        assert!(notice.contains("workspace service: ready"));
        assert!(notice.contains("servers: python, rust"));
        assert!(notice.contains("indexed files: 42"));
        assert!(notice.contains("symbols: 300"));
        assert!(notice.contains("rust: rust-analyzer missing"));

        handle.join().expect("status thread");
        let _ = std::fs::remove_file(&socket_path);
        let _ = std::fs::remove_dir_all(project);
    }

    #[test]
    fn workspace_service_status_degraded_includes_log_excerpt() {
        let project = temp_project("workspace-log");
        let daemon = project.join(".burin").join("daemon");
        std::fs::create_dir_all(&daemon).expect("mkdir daemon");
        let log_lines = (0..90)
            .map(|n| format!("daemon line {n}"))
            .collect::<Vec<_>>()
            .join("\n");
        std::fs::write(daemon.join("daemon.log"), log_lines).expect("write daemon log");

        let status = workspace_service_status(project.to_str().expect("utf8 project"));
        assert_eq!(status["ready"], json!(false));
        assert_eq!(status["state"], json!("not_running"));
        let excerpt = status["log_excerpt"].as_str().expect("log excerpt");
        assert!(!excerpt.contains("daemon line 0"));
        assert!(excerpt.contains("daemon line 10"));
        assert!(excerpt.contains("daemon line 89"));

        let notice = render_lsp_status_from_workspace(&status);
        assert!(notice.contains("workspace service: degraded"));
        assert!(notice.contains("no daemon state file exists"));
        assert!(notice.contains("daemon.log"));
        let _ = std::fs::remove_dir_all(project);
    }
}
