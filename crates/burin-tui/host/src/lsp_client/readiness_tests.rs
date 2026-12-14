use super::*;

const SERVER: &str = r#"
import json, pathlib, sys, threading
root = pathlib.Path(__file__).resolve().parent
mode = sys.argv[1]
lock = threading.Lock()
configured = False
ready = False
def send(message):
    body = json.dumps(message).encode()
    with lock:
        sys.stdout.buffer.write(b'Content-Length: %d\r\n\r\n' % len(body) + body)
        sys.stdout.buffer.flush()
def finish_loading():
    global ready
    ready = True
    if mode.startswith('quiescent'):
        send({'jsonrpc':'2.0','method':'experimental/serverStatus','params':{'quiescent':True}})
    else:
        send({'jsonrpc':'2.0','method':'$/progress','params':{'token':'project','value':{'kind':'end'}}})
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
        assert message['params']['capabilities']['window']['workDoneProgress']
        assert message['params']['capabilities']['experimental']['serverStatusNotification']
        assert message['params']['initializationOptions'] == {'check':False}
        # JSON-RPC request IDs are scoped to the sender. This server request
        # deliberately shares the client's outstanding initialize ID.
        send({'jsonrpc':'2.0','id':1,'method':'workspace/configuration','params':{'items':[{'section':'vendor'},{'section':'unknown'}]}})
    elif method is None and message.get('id') == 1:
        assert message['result'] == [{'check':False},None]
        send({'jsonrpc':'2.0','id':'folders','method':'workspace/workspaceFolders','params':None})
    elif method is None and message.get('id') == 'folders':
        assert message['result'] == [{'uri':root.as_uri(),'name':root.name}], message
        configured = True
        if mode == 'quiescent-early':
            # Quiet while initializing; the work only starts once the file is opened.
            send({'jsonrpc':'2.0','method':'experimental/serverStatus','params':{'quiescent':True}})
        send({'jsonrpc':'2.0','id':1,'result':{'capabilities':{'referencesProvider':True}}})
    elif method == 'textDocument/didOpen':
        assert configured
        if mode.startswith('quiescent'):
            send({'jsonrpc':'2.0','method':'experimental/serverStatus','params':{'quiescent':False}})
        else:
            send({'jsonrpc':'2.0','method':'$/progress','params':{'token':'project','value':{'kind':'begin','title':'loading'}}})
        # The no-readiness control never finishes, so a slow runner cannot let it win the race.
        if mode != 'unready':
            timer = threading.Timer(1.2, finish_loading)
            timer.daemon = True
            timer.start()
    elif method == 'textDocument/references':
        if not ready:
            send({'jsonrpc':'2.0','id':message['id'],'error':{'code':-32002,'message':'query before project readiness'}})
        else:
            send({'jsonrpc':'2.0','id':message['id'],'result':[{'uri':(root/'source.vendor').as_uri(),'range':{'start':{'line':0,'character':0},'end':{'line':0,'character':3}}}]})
    elif method is not None and 'id' in message:
        send({'jsonrpc':'2.0','id':message['id'],'error':{'code':-32601,'message':'method not found'}})
    elif method == 'exit':
        break
"#;

#[test]
fn semantic_query_waits_for_configured_quiescence_and_project_progress() {
    let python = std::process::Command::new("python3")
        .arg("--version")
        .output()
        .expect("Python is required for the existing host transport fixture");
    assert!(python.status.success());
    for (mode, readiness) in [
        ("quiescent", Readiness::Quiescent),
        ("quiescent-early", Readiness::Quiescent),
        ("progress", Readiness::ProjectLoaded),
        ("unready", Readiness::Initialized),
    ] {
        let root = tempfile::tempdir().unwrap();
        let project_root = root.path().canonicalize().unwrap();
        let script = root.path().join("server.py");
        std::fs::write(&script, SERVER).unwrap();
        let file = root.path().join("source.vendor");
        std::fs::write(&file, "old\n").unwrap();
        let server = ResolvedServer {
            language_id: "vendor".into(),
            server_name: "Readiness test".into(),
            executable: PathBuf::from("/usr/bin/env"),
            arguments: vec![
                "python3".into(),
                script.to_string_lossy().into_owned(),
                mode.into(),
            ],
            workspace_root: project_root.clone(),
            semantic: SemanticProfile {
                readiness,
                initialization_options: json!({"check":false}),
                configuration_sections: vec!["vendor".into()],
            },
        };
        let source = source_file(&json!({"path":"source.vendor"}), &project_root).unwrap();
        let result = query(&server, &source, "textDocument/references", json!({}));
        if readiness == Readiness::Initialized {
            assert!(
                matches!(result, Err(LspQueryError::Failed(ref details)) if details.contains("query before project readiness")),
                "the no-readiness control must reach and fail the premature query"
            );
            continue;
        }
        let result = result.unwrap_or_else(|_| {
            panic!("{mode} must finish configuration and readiness before the query")
        });
        let references = reference_result(&result);
        assert_eq!(
            references["locations"].as_array().unwrap().len(),
            1,
            "{mode}: {references}"
        );
    }
}

#[test]
fn semantic_readiness_has_a_deadline_and_rejects_unfinished_loading() {
    let mut child = std::process::Command::new("/bin/cat")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    let stdin = child.stdin.take().unwrap();
    let (sender, messages) = mpsc::channel();
    sender.send(Ok(json!({"jsonrpc":"2.0","method":"experimental/serverStatus","params":{"quiescent":false}}))).unwrap();
    let mut session = Session {
        child,
        stdin,
        messages,
        reader: None,
        semantic: SemanticProfile {
            readiness: Readiness::Quiescent,
            ..SemanticProfile::default()
        },
        workspace_folders: Value::Null,
        quiescent: false,
        active_progress: BTreeSet::new(),
        progress_ends: 0,
    };
    let expired = session.drain_notifications(Instant::now()).unwrap_err();
    assert!(
        expired.contains("notification drain timed out"),
        "{expired}"
    );
    let error = session
        .wait_ready(0, Instant::now() + Duration::from_millis(20))
        .unwrap_err();
    assert!(error.contains("startup deadline"), "{error}");
}
