//! Bounded stdio LSP requests for the headless host.
//!
//! One request owns one server process, which keeps cancellation and process
//! cleanup tied to the host call. Server selection is data owned by
//! `lsp_registry`, not a language switch in this transport. Renames are not
//! served here: Harn's code index owns them, including the references a
//! server's own rename edit misses.

use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Read, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Stdio};
use std::sync::mpsc::{self, Receiver};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

use burin_tui_permissions::permission_policy::{workspace_trust_denies_mutations, TrustLevel};
use burin_tui_protocol::HostResponse;
use serde_json::{json, Value};
use url::Url;

use crate::lsp_registry::{LspServerRegistry, Readiness, ResolvedServer, SemanticProfile};

const REQUEST_TIMEOUT: Duration = Duration::from_secs(20);
const STARTUP_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_MESSAGE_BYTES: usize = 8 * 1024 * 1024;
// Harn's project-loaded contract permits servers without progress reporting,
// while waiting for any reported project work to finish before a query.
const PROJECT_LOAD_GRACE: Duration = Duration::from_secs(2);

#[cfg(all(test, unix))]
#[path = "lsp_client/readiness_tests.rs"]
mod readiness_tests;

struct SourceFile {
    path: PathBuf,
    text: String,
    uri: String,
    line: usize,
    col: usize,
}

pub(super) fn dispatch(
    op: &str,
    args: &Value,
    project_root: &Path,
    explicit_trust: Option<TrustLevel>,
) -> HostResponse {
    if op != "references" {
        return response_error("unsupported headless LSP operation");
    }
    let trusted =
        !workspace_trust_denies_mutations(&project_root.to_string_lossy(), explicit_trust);
    let registry = LspServerRegistry::for_project(project_root, trusted);
    let source = match source_file(args, project_root) {
        Ok(source) => source,
        Err(error) => return response_error(&error),
    };
    if let Some(expected) = args
        .get("expected_symbol")
        .and_then(Value::as_str)
        .filter(|expected| !expected.is_empty())
    {
        if !source_position_names_symbol(&source.text, source.line, source.col, expected) {
            return response_error("LSP position does not name the requested symbol");
        }
    }
    let extension = source
        .path
        .extension()
        .and_then(|value| value.to_str())
        .unwrap_or("");
    let servers = registry.resolve_candidates(extension, project_root, &source.path);
    if servers.is_empty() {
        return response_unavailable("No language server is installed for this file");
    }
    match query_candidates(
        &servers,
        &source,
        "textDocument/references",
        json!({
            "textDocument": {"uri": source.uri},
            "position": {"line": source.line, "character": source.col},
            "context": {"includeDeclaration": true}
        }),
    ) {
        Ok(result) => HostResponse::Ok(reference_result(&result)),
        Err(LspQueryError::Unavailable(details)) => response_unavailable(&details),
        Err(LspQueryError::Failed(details)) => response_error(&details),
    }
}

fn source_file(args: &Value, root: &Path) -> Result<SourceFile, String> {
    let raw = args
        .get("path")
        .or_else(|| args.get("file"))
        .and_then(Value::as_str)
        .filter(|value| !value.is_empty())
        .ok_or("path is required")?;
    let path = if Path::new(raw).is_absolute() {
        PathBuf::from(raw)
    } else {
        root.join(raw)
    };
    let path = path
        .canonicalize()
        .map_err(|error| format!("cannot open source file: {error}"))?;
    if !path.starts_with(root) || !path.is_file() {
        return Err("source file is outside the project root".into());
    }
    let text = std::fs::read_to_string(&path)
        .map_err(|error| format!("cannot read source file: {error}"))?;
    let uri = Url::from_file_path(&path)
        .map_err(|_| "cannot form source file URI")?
        .to_string();
    let line = args
        .get("line")
        .and_then(Value::as_u64)
        .unwrap_or(1)
        .saturating_sub(1) as usize;
    let col = args
        .get("col")
        .or_else(|| args.get("character"))
        .and_then(Value::as_u64)
        .unwrap_or(1)
        .saturating_sub(1) as usize;
    Ok(SourceFile {
        path,
        text,
        uri,
        line,
        col,
    })
}

/// Positions are LSP UTF-16 columns; compare the selected source identifier
/// before letting a model-supplied cursor rename a different symbol.
fn source_position_names_symbol(text: &str, line: usize, col: usize, symbol: &str) -> bool {
    if symbol.is_empty() {
        return false;
    }
    let Some(source_line) = text.split('\n').nth(line) else {
        return false;
    };
    source_line.match_indices(symbol).any(|(start_byte, _)| {
        let end_byte = start_byte + symbol.len();
        let start_col = source_line[..start_byte].encode_utf16().count();
        let end_col = start_col + symbol.encode_utf16().count();
        let before = source_line[..start_byte].chars().next_back();
        let after = source_line[end_byte..].chars().next();
        let continues_identifier = |character: Option<char>| {
            character.is_some_and(|character| {
                character.is_alphanumeric() || matches!(character, '_' | '$')
            })
        };
        start_col <= col
            && col < end_col
            && !continues_identifier(before)
            && !continues_identifier(after)
    })
}

struct Session {
    child: Child,
    stdin: ChildStdin,
    messages: Receiver<Result<Value, String>>,
    reader: Option<JoinHandle<()>>,
    semantic: SemanticProfile,
    workspace_folders: Value,
    quiescent: bool,
    active_progress: BTreeSet<String>,
    progress_ends: u64,
}

impl Session {
    fn start(server: &ResolvedServer, project_root: &Path) -> Result<Self, String> {
        let mut command = burin_tui_util::repo_command::repo_command(&server.executable);
        // Its own group marks it as one of the programs the session started,
        // see `burin_tui_util::started_programs`.
        #[cfg(unix)]
        std::os::unix::process::CommandExt::process_group(&mut command, 0);
        let mut child = command
            .args(&server.arguments)
            .current_dir(project_root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .map_err(|error| format!("language server failed to start: {error}"))?;
        let stdin = child.stdin.take().ok_or("language server has no stdin")?;
        let stdout = child.stdout.take().ok_or("language server has no stdout")?;
        let (sender, messages) = mpsc::channel();
        let reader = std::thread::spawn(move || {
            let mut stdout = BufReader::new(stdout);
            loop {
                let message = read_frame(&mut stdout);
                let failed = message.is_err();
                if sender.send(message).is_err() || failed {
                    break;
                }
            }
        });
        Ok(Self {
            child,
            stdin,
            messages,
            reader: Some(reader),
            semantic: server.semantic.clone(),
            workspace_folders: Value::Null,
            quiescent: false,
            active_progress: BTreeSet::new(),
            progress_ends: 0,
        })
    }

    fn send(&mut self, message: &Value) -> Result<(), String> {
        let body = serde_json::to_vec(message).map_err(|error| error.to_string())?;
        write!(self.stdin, "Content-Length: {}\r\n\r\n", body.len())
            .and_then(|()| self.stdin.write_all(&body))
            .and_then(|()| self.stdin.flush())
            .map_err(|error| format!("language server write failed: {error}"))
    }

    fn request(&mut self, id: u64, method: &str, params: Value) -> Result<Value, String> {
        self.request_until(id, method, params, Instant::now() + REQUEST_TIMEOUT)
    }

    fn request_until(
        &mut self,
        id: u64,
        method: &str,
        params: Value,
        deadline: Instant,
    ) -> Result<Value, String> {
        self.send(&json!({"jsonrpc":"2.0", "id":id, "method":method, "params":params}))?;
        let message = self.response(id, method, deadline)?;
        if let Some(error) = message.get("error") {
            return Err(format!("language server {method} failed: {error}"));
        }
        response_payload(&message, method)
    }

    /// Wait for the response to `id`, observing every server message before it.
    fn response(&mut self, id: u64, method: &str, deadline: Instant) -> Result<Value, String> {
        loop {
            if Instant::now() >= deadline {
                return Err(format!("language server {method} timed out"));
            }
            let remaining = deadline.saturating_duration_since(Instant::now());
            let message = self
                .messages
                .recv_timeout(remaining)
                .map_err(|_| format!("language server {method} timed out or closed"))??;
            if message.get("method").is_none()
                && message.get("id").and_then(Value::as_u64) == Some(id)
            {
                return Ok(message);
            }
            self.observe(&message)?;
        }
    }

    /// A server handles messages in order, so every status it reported while
    /// processing earlier notifications arrives before this request's reply.
    /// LSP requires a `MethodNotFound` error for an unknown `$/` request.
    fn sync(&mut self, id: u64, deadline: Instant) -> Result<(), String> {
        let method = "$/burin/readinessBarrier";
        self.send(&json!({"jsonrpc":"2.0", "id":id, "method":method, "params":{}}))?;
        self.response(id, method, deadline).map(drop)
    }

    fn observe(&mut self, message: &Value) -> Result<(), String> {
        let Some(method) = message.get("method").and_then(Value::as_str) else {
            return Ok(());
        };
        if let Some(id) = message.get("id") {
            let result = match method {
                "workspace/configuration" => self.semantic.configuration(&message["params"]),
                "workspace/workspaceFolders" => self.workspace_folders.clone(),
                "window/workDoneProgress/create" | "client/registerCapability"
                | "client/unregisterCapability" | "window/showMessageRequest" => Value::Null,
                "workspace/applyEdit" => json!({"applied":false}),
                _ => return self.send(&json!({"jsonrpc":"2.0","id":id,"error":{"code":-32601,"message":"method not found"}})),
            };
            return self.send(&json!({"jsonrpc":"2.0","id":id,"result":result}));
        }
        match method {
            "experimental/serverStatus" => {
                self.quiescent = message
                    .pointer("/params/quiescent")
                    .and_then(Value::as_bool)
                    .unwrap_or(false)
            }
            "$/progress" => {
                if let Some(token) = message.pointer("/params/token") {
                    match message
                        .pointer("/params/value/kind")
                        .and_then(Value::as_str)
                    {
                        Some("begin") => {
                            self.active_progress.insert(token.to_string());
                        }
                        Some("end") => {
                            self.active_progress.remove(&token.to_string());
                            self.progress_ends += 1;
                        }
                        _ => {}
                    }
                }
            }
            _ => {}
        }
        Ok(())
    }

    fn drain_notifications(&mut self, deadline: Instant) -> Result<(), String> {
        while let Ok(message) = self.messages.try_recv() {
            if Instant::now() >= deadline {
                return Err("language server startup notification drain timed out".into());
            }
            self.observe(&message?)?;
        }
        Ok(())
    }

    fn wait_ready(&mut self, ends_before: u64, deadline: Instant) -> Result<(), String> {
        let grace_until = Instant::now() + PROJECT_LOAD_GRACE;
        loop {
            let now = Instant::now();
            let ready = match self.semantic.readiness {
                Readiness::Initialized => true,
                // `sync` after `didOpen` already delivered any status the open produced.
                Readiness::Quiescent => self.quiescent,
                Readiness::ProjectLoaded => {
                    self.active_progress.is_empty()
                        && (self.progress_ends > ends_before || now >= grace_until)
                }
            };
            if ready {
                return Ok(());
            }
            if now >= deadline {
                return Err("language server was not ready for semantic queries before the startup deadline".into());
            }
            let settling = self.semantic.readiness == Readiness::ProjectLoaded
                && self.active_progress.is_empty();
            let until = if settling {
                grace_until.min(deadline)
            } else {
                deadline
            };
            match self
                .messages
                .recv_timeout(until.saturating_duration_since(now))
            {
                Ok(message) => self.observe(&message?)?,
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    return Err("language server closed before semantic readiness".into())
                }
            }
        }
    }
}

fn response_payload(message: &Value, method: &str) -> Result<Value, String> {
    message
        .get("result")
        .cloned()
        .ok_or_else(|| format!("language server {method} response omitted result"))
}

impl Drop for Session {
    fn drop(&mut self) {
        let _ = self.send(&json!({"jsonrpc":"2.0", "method":"exit", "params":{}}));
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            let _ = reader.join();
        }
    }
}

fn read_frame(reader: &mut impl BufRead) -> Result<Value, String> {
    let mut length = None;
    let mut terminated = false;
    for _ in 0..32 {
        let mut header = String::new();
        if reader
            .take(8193)
            .read_line(&mut header)
            .map_err(|error| error.to_string())?
            == 0
        {
            return Err("language server closed stdout".into());
        }
        if header.len() > 8192 {
            return Err("language server sent an oversized header".into());
        }
        if header == "\r\n" || header == "\n" {
            terminated = true;
            break;
        }
        if let Some(value) = header.split_once(':') {
            if value.0.eq_ignore_ascii_case("Content-Length") {
                length = value.1.trim().parse::<usize>().ok();
            }
        }
    }
    if !terminated {
        return Err("language server sent too many headers".into());
    }
    let length = length
        .filter(|value| *value <= MAX_MESSAGE_BYTES)
        .ok_or("language server sent no valid bounded Content-Length")?;
    let mut body = vec![0; length];
    reader
        .read_exact(&mut body)
        .map_err(|error| error.to_string())?;
    serde_json::from_slice(&body)
        .map_err(|error| format!("language server sent invalid JSON: {error}"))
}

enum LspQueryError {
    Unavailable(String),
    Failed(String),
}

fn query_candidates(
    servers: &[ResolvedServer],
    source: &SourceFile,
    method: &str,
    params: Value,
) -> Result<Value, LspQueryError> {
    let mut last_unavailable = "No language server is installed for this file".to_owned();
    for server in servers {
        match query(server, source, method, params.clone()) {
            Ok(result) => return Ok(result),
            Err(LspQueryError::Failed(details)) => return Err(LspQueryError::Failed(details)),
            Err(LspQueryError::Unavailable(details)) => last_unavailable = details,
        }
    }
    Err(LspQueryError::Unavailable(last_unavailable))
}

fn query(
    server: &ResolvedServer,
    source: &SourceFile,
    method: &str,
    params: Value,
) -> Result<Value, LspQueryError> {
    let root = &server.workspace_root;
    let root_uri = Url::from_file_path(root)
        .map_err(|_| LspQueryError::Failed("cannot form project URI".into()))?
        .to_string();
    let mut session = Session::start(server, root).map_err(LspQueryError::Unavailable)?;
    session.workspace_folders = json!([{
        "uri": root_uri, "name": root.file_name().unwrap_or_default().to_string_lossy()
    }]);
    let startup_deadline = Instant::now() + STARTUP_TIMEOUT;
    session.request_until(1, "initialize", json!({
        "processId": std::process::id(), "rootUri": root_uri,
        "rootPath": root.to_string_lossy(),
        "workspaceFolders": session.workspace_folders,
        "initializationOptions": server.semantic.initialization_options,
        "capabilities": {"workspace":{"configuration":true,"workspaceFolders":true},
            "textDocument":{"references":{}},
            "general":{"positionEncodings":["utf-16"]},
            "window":{"workDoneProgress":true},"experimental":{"serverStatusNotification":true}}
    }), startup_deadline).map_err(LspQueryError::Unavailable)?;
    session
        .send(&json!({"jsonrpc":"2.0", "method":"initialized", "params":{}}))
        .map_err(LspQueryError::Unavailable)?;
    session
        .drain_notifications(startup_deadline)
        .map_err(LspQueryError::Failed)?;
    let ends_before = session.progress_ends;
    session.send(&json!({"jsonrpc":"2.0", "method":"textDocument/didOpen", "params":{
        "textDocument":{"uri":source.uri,"languageId":server.language_id,"version":1,"text":source.text}
    }})).map_err(LspQueryError::Unavailable)?;
    if server.semantic.readiness == Readiness::Quiescent {
        // A quiescent report from initialization says nothing about the opened file.
        session
            .sync(2, startup_deadline)
            .map_err(LspQueryError::Failed)?;
    }
    session
        .wait_ready(ends_before, startup_deadline)
        .map_err(LspQueryError::Failed)?;
    #[cfg(test)]
    eprintln!(
        "LSP readiness before {method}: server={} policy={:?} quiescent={} active_progress={}",
        server.server_name,
        server.semantic.readiness,
        session.quiescent,
        session.active_progress.len()
    );
    session
        .request(3, method, params)
        .map_err(LspQueryError::Failed)
}

fn reference_result(result: &Value) -> Value {
    let rows = match result {
        Value::Null => return json!({"success":true,"locations":[]}),
        Value::Array(rows) => rows,
        _ => return json!({"success":false,"locations":[]}),
    };
    let locations = rows
        .iter()
        .map(|row| {
            let uri = row.get("uri")?.as_str()?;
            let path = Url::parse(uri).ok()?.to_file_path().ok()?;
            let start = row.get("range")?.get("start")?;
            Some(json!({
                "path": path.to_string_lossy(),
                "line": start.get("line")?.as_u64()? + 1,
                "col": start.get("character")?.as_u64()? + 1
            }))
        })
        .collect::<Option<Vec<_>>>();
    // The server answered successfully even when the measured reference set is empty.
    match locations {
        Some(locations) => json!({"success":true,"locations":locations}),
        None => json!({"success":false,"locations":[]}),
    }
}

fn response_unavailable(details: &str) -> HostResponse {
    HostResponse::Ok(json!({"success":false,"locations":[],"message":details}))
}

fn response_error(message: &str) -> HostResponse {
    HostResponse::Ok(json!({"success":false,"locations":[],"message":message}))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{BurinHostResponder, HostConfig};
    use burin_tui_protocol::HostResponder;

    #[test]
    fn a_successful_empty_reference_response_is_a_measured_zero() {
        assert_eq!(
            response_payload(&json!({"id":2}), "textDocument/references"),
            Err("language server textDocument/references response omitted result".into())
        );
        assert_eq!(
            response_payload(&json!({"id":2,"result":null}), "textDocument/references"),
            Ok(Value::Null)
        );
        let empty = reference_result(&json!([]));
        assert_eq!(empty["success"], true);
        assert_eq!(empty["locations"], json!([]));
        assert_eq!(reference_result(&Value::Null)["success"], true);
        assert_eq!(reference_result(&json!([{"uri":"bad"}]))["success"], false);
        assert_eq!(
            reference_result(&json!({"unexpected":true}))["success"],
            false
        );

        let unavailable = response_unavailable("no server");
        let HostResponse::Ok(unavailable) = unavailable else {
            panic!("unavailable references need a typed response")
        };
        assert_eq!(unavailable["success"], false);
        assert_eq!(unavailable["locations"], json!([]));
    }

    #[test]
    fn a_reference_position_must_name_the_claimed_symbol_in_utf16_columns() {
        let text = "😀 old_name = 1; old_name_suffix = 2\n";
        assert!(source_position_names_symbol(text, 0, 3, "old_name"));
        assert!(source_position_names_symbol(text, 0, 6, "old_name"));
        assert!(!source_position_names_symbol(text, 0, 0, "old_name"));
        assert!(!source_position_names_symbol(text, 0, 18, "old_name"));
        assert!(!source_position_names_symbol(text, 1, 0, "old_name"));
    }

    #[cfg(not(windows))]
    #[test]
    fn model_tool_channel_uses_discovered_server_for_references() {
        // HARN_STATE_DIR is process-wide. Run this case in its own test process
        // so CI's ambient state root cannot redirect metadata writes into the
        // checkout and parallel tests keep their own state.
        if std::env::var_os("BURIN_LSP_DISCOVERY_TEST_CHILD").is_none() {
            let state = tempfile::tempdir().unwrap();
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "lsp_client::tests::model_tool_channel_uses_discovered_server_for_references",
                ])
                .env("BURIN_LSP_DISCOVERY_TEST_CHILD", "1")
                .env("HARN_STATE_DIR", state.path().join("state"))
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "isolated LSP test failed:\n{}\n{}",
                String::from_utf8_lossy(&output.stdout),
                String::from_utf8_lossy(&output.stderr)
            );
            return;
        }
        if std::process::Command::new("python3")
            .arg("--version")
            .output()
            .is_err()
        {
            return;
        }
        let root = tempfile::tempdir().unwrap();
        let server = root.path().join("vendor_server.py");
        std::fs::write(&server, r#"
import json, pathlib, sys
root = pathlib.Path(__file__).parent
while True:
    headers = {}
    line = sys.stdin.buffer.readline()
    if not line: break
    while line not in (b'\r\n', b'\n'):
        key, value = line.decode().split(':', 1)
        headers[key.lower()] = value.strip()
        line = sys.stdin.buffer.readline()
    message = json.loads(sys.stdin.buffer.read(int(headers['content-length'])))
    method = message.get('method')
    if method == 'initialize':
        result = {'capabilities': {'referencesProvider': True}}
    elif method == 'textDocument/references':
        result = [] if message['params']['position']['character'] == 6 else [
            {'uri': (root / 'alpha.vendor').as_uri(), 'range': {'start': {'line': 0, 'character': 0}, 'end': {'line': 0, 'character': 3}}},
            {'uri': (root / 'beta.vendor').as_uri(), 'range': {'start': {'line': 0, 'character': 4}, 'end': {'line': 0, 'character': 7}}}]
    else:
        continue
    response = {'jsonrpc': '2.0', 'id': message['id'], 'result': result}
    body = json.dumps(response).encode()
    sys.stdout.buffer.write(b'Content-Length: %d\r\n\r\n' % len(body) + body)
    sys.stdout.buffer.flush()
"#).unwrap();
        std::fs::write(root.path().join("alpha.vendor"), "old = 1\n// old stays\n").unwrap();
        std::fs::write(root.path().join("beta.vendor"), "use(old)\n").unwrap();
        std::fs::create_dir(root.path().join(".burin")).unwrap();
        let config = json!([{"languageId":"vendor","serverName":"Vendor",
            "candidates":[
                {"path":std::env::current_exe().unwrap(),"extraArgs":["--invalid-lsp-option"]},
                {"path":"/usr/bin/env","extraArgs":["python3",server]}
            ],
            "fileExtensions":["vendor"]}]);
        std::fs::write(
            root.path().join(".burin/lsp-servers.json"),
            config.to_string(),
        )
        .unwrap();
        let host = BurinHostResponder::with_config(
            root.path(),
            HostConfig {
                explicit_workspace_trust: Some(TrustLevel::Trusted),
                ..HostConfig::default()
            },
        );
        let source = json!({"path":"alpha.vendor","line":1,"col":1});
        let references = host.respond(
            "builtin_call",
            &json!({"name":"lsp.references","args":[source.clone()]}),
        );
        let HostResponse::Ok(references) = references else {
            panic!("references unavailable")
        };
        assert_eq!(references["locations"].as_array().unwrap().len(), 2);
        let empty = host.respond(
            "builtin_call",
            &json!({"name":"lsp.references","args":[{
                "path":"alpha.vendor","line":1,"col":7
            }]}),
        );
        let HostResponse::Ok(empty) = empty else {
            panic!("empty reference query should still be answered")
        };
        assert_eq!(empty["success"], true);
        assert_eq!(empty["locations"], json!([]));
        let wrong_reference = host.respond(
            "builtin_call",
            &json!({"name":"lsp.references","args":[{
                "path":"alpha.vendor","line":1,"col":1,"expected_symbol":"other"
            }]}),
        );
        let HostResponse::Ok(wrong_reference) = wrong_reference else {
            panic!("mismatched reference position needs a typed refusal")
        };
        assert_eq!(wrong_reference["success"], false);
        assert_eq!(wrong_reference["locations"], json!([]));
        std::fs::remove_file(root.path().join(".burin/lsp-servers.json")).unwrap();
        let unavailable = host.respond(
            "builtin_call",
            &json!({"name":"lsp.references","args":[source.clone()]}),
        );
        let HostResponse::Ok(unavailable) = unavailable else {
            panic!("missing server should have an explicit unavailable result")
        };
        assert_eq!(unavailable["success"], false, "{unavailable}");
        let discovered = root.path().join("bin/vendor-lsp");
        std::fs::create_dir_all(discovered.parent().unwrap()).unwrap();
        std::fs::write(
            &discovered,
            format!("#!/bin/sh\nexec python3 '{}'\n", server.display()),
        )
        .unwrap();
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&discovered, std::fs::Permissions::from_mode(0o755)).unwrap();
        let state_root = burin_tui_util::paths::harn_state_dir(root.path());
        assert_eq!(
            state_root,
            PathBuf::from(std::env::var_os("HARN_STATE_DIR").unwrap())
        );
        let metadata = state_root.join("metadata/toolchain");
        std::fs::create_dir_all(&metadata).unwrap();
        std::fs::write(
            metadata.join("entries.json"),
            r#"{"namespace":"toolchain","entries":{".":{"languageServers":[{"languageId":"vendor","command":"vendor-lsp","fileExtensions":["vendor"]}]}}}"#,
        )
        .unwrap();
        let discovered_references = host.respond(
            "builtin_call",
            &json!({"name":"lsp.references","args":[source]}),
        );
        let HostResponse::Ok(discovered_references) = discovered_references else {
            panic!("discovered server references unavailable")
        };
        assert_eq!(
            discovered_references["locations"].as_array().unwrap().len(),
            2,
            "{discovered_references}"
        );
    }
}
