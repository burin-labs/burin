use serde_json::{json, Value};
use std::collections::HashSet;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;

const INPUT_TOKENS: usize = 7;
const OUTPUT_TOKENS: usize = 4;
pub const REPORTED_TOKENS: Option<(usize, usize)> = Some((INPUT_TOKENS, OUTPUT_TOKENS));
pub const RESOURCE_SELECTORS: [&str; 3] = [
    "BURIN_PROVIDER_CATALOG_PATH",
    "BURIN_PROVIDER_CATALOG",
    "BURIN_PIPELINE",
];

pub fn assert_usage(record: &Value, physical_requests: usize) {
    assert_eq!(record["usage"]["call_count"], physical_requests);
    assert_eq!(
        record["usage"]["input_tokens"],
        physical_requests * INPUT_TOKENS
    );
    assert_eq!(
        record["usage"]["output_tokens"],
        physical_requests * OUTPUT_TOKENS
    );
}

pub fn isolate_provider_environment(
    pipelines: &std::path::Path,
) -> burin_tui_util::test_env::EnvGuard {
    let catalog = burin_tui_util::model_catalog::ProviderCatalog::load(
        pipelines
            .parent()
            .unwrap()
            .join("provider-catalog/provider-catalog.json"),
    )
    .expect("bundled provider catalog");
    let mut keys = burin_tui_util::provider_env::catalog_runtime_env_keys(&catalog);
    keys.extend(RESOURCE_SELECTORS.map(str::to_string));
    keys.extend([
        "BURIN_EVAL_ENV_FILE".to_string(),
        "BURIN_EVAL_DOTENV_PATH".to_string(),
        "BURIN_CREDENTIAL_STORE_PATH".to_string(),
        "HARN_HOST_PROVIDERS_CONFIG".to_string(),
        "HARN_PROVIDERS_CONFIG".to_string(),
        "BURIN_LLM_MOCK_PATH".to_string(),
    ]);
    burin_tui_util::test_env::EnvGuard::new(&keys.iter().map(String::as_str).collect::<Vec<_>>())
}

pub fn assert_receipts(calls: &[Value], requests: &[Value]) {
    fn wire_field<'a>(request: &'a Value, field: &Value) -> Option<&'a Value> {
        let pointer = format!("/{}", field.as_str().unwrap().replace('.', "/"));
        request.pointer(&pointer)
    }
    assert_eq!(
        calls.len(),
        requests.len(),
        "every physical request needs a persisted receipt"
    );
    let mut identities = HashSet::new();
    for (call, request) in calls.iter().zip(requests) {
        assert!(identities.insert(call["call_id"].as_str().expect("call identity").to_string()));
        let role = call["call_role"].as_str().expect("semantic call role");
        assert!(!["", "unknown", "unattributed"].contains(&role), "{call}");
        assert!(
            ["disabled", "enabled", "adaptive", "effort"].contains(
                &call["resolved_mode"]
                    .as_str()
                    .expect("resolved reasoning mode")
            ),
            "{call}"
        );
        match call["sent_status"].as_str() {
            Some("carried") => assert_eq!(
                wire_field(request, &call["sent_field"]),
                Some(&call["sent_value"]),
                "receipt matches actual wire bytes"
            ),
            Some("omitted") => {
                assert!(call["sent_field"].is_null());
                assert!(call["sent_value"].is_null());
                let fields = call["candidate_fields"].as_array().unwrap();
                assert!(!fields.is_empty(), "omission needs a known field census");
                for field in fields {
                    assert!(wire_field(request, field).is_none(), "{call}");
                }
            }
            _ => panic!("wire effort must be measured: {call}"),
        }
    }
}

pub struct Provider {
    address: SocketAddr,
    stopped: Arc<AtomicBool>,
    invalid_classifier: Arc<AtomicBool>,
    requests: Arc<Mutex<Vec<Value>>>,
    thread: Option<thread::JoinHandle<()>>,
}

impl Provider {
    pub fn start(invalid_classifier: bool) -> Self {
        Self::start_with_usage(invalid_classifier, REPORTED_TOKENS)
    }

    pub fn start_with_usage(invalid_classifier: bool, tokens: Option<(usize, usize)>) -> Self {
        Self::start_with_dispatch(invalid_classifier, tokens, Vec::new())
    }

    /// Decide from the actual request history, including any served prefix.
    #[allow(dead_code)]
    pub fn start_with_run(command: &str) -> Self {
        Self::start_with_runs(&[command])
    }

    /// One command after the other. Asked to review a command, it approves only
    /// the first.
    #[allow(dead_code)]
    pub fn start_with_runs(commands: &[&str]) -> Self {
        assert!(commands.iter().all(|command| !command.is_empty()));
        let run = |command: &&str| ("run", json!({"command": command}));
        Self::start_with_tools(commands.iter().map(run).collect())
    }

    /// Ask for these tools, one per reply, then answer.
    #[allow(dead_code)]
    pub fn start_with_tools(calls: Vec<(&'static str, Value)>) -> Self {
        Self::start_with_dispatch(false, REPORTED_TOKENS, calls)
    }

    fn start_with_dispatch(
        invalid_classifier: bool,
        tokens: Option<(usize, usize)>,
        calls: Vec<(&'static str, Value)>,
    ) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let stopped = Arc::new(AtomicBool::new(false));
        let invalid_classifier = Arc::new(AtomicBool::new(invalid_classifier));
        let requests = Arc::new(Mutex::new(Vec::new()));
        let stop = stopped.clone();
        let captured = requests.clone();
        let invalid = invalid_classifier.clone();
        let thread = thread::spawn(move || {
            for stream in listener.incoming() {
                let mut stream = stream.unwrap();
                if stop.load(Ordering::Acquire) {
                    break;
                }
                let Some((method, path, request)) = read_request(&mut stream) else {
                    continue;
                };
                let (content_type, body) = if method == "POST" {
                    captured.lock().unwrap().push(request.clone());
                    reply(
                        &path,
                        &request,
                        invalid.load(Ordering::Acquire),
                        tokens,
                        &calls,
                    )
                } else {
                    (
                        "application/json",
                        json!({"object":"list", "data":[
                            {"id":"openai/gpt-oss-120b","object":"model"},
                            {"id":"gemini-3.6-flash","object":"model"}
                        ]})
                        .to_string(),
                    )
                };
                write!(stream,
                    "HTTP/1.1 200 OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                    body.len()).unwrap();
            }
        });
        Self {
            address,
            stopped,
            invalid_classifier,
            requests,
            thread: Some(thread),
        }
    }

    pub fn root(&self) -> String {
        format!("http://{}", self.address)
    }

    pub fn host_config(&self, project: &std::path::Path) -> std::path::PathBuf {
        let path = project.join("fixture-providers.toml");
        let mut config = String::new();
        for (provider, suffix) in [("groq", "/groq/v1"), ("gemini", "")] {
            config.push_str(&format!(
                "[providers.{provider}]\nbase_url = {endpoint:?}\n\
                 [providers.{provider}.data_controls]\n\
                 training_default = \"does_not_train\"\n\
                 retention_default = \"retained\"\n\
                 control_scope = \"none\"\n\
                 checked_on = \"2026-10-29\"\n\
                 sources = []\n\
                 note = \"Owned loopback fixture captures synthetic requests in memory; no training or external forwarding.\"\n",
                endpoint = format!("{}{suffix}", self.root()),
            ));
        }
        std::fs::write(&path, config).expect("declare owned loopback provider facts");
        path
    }

    pub fn requests(&self) -> Vec<Value> {
        self.requests.lock().unwrap().clone()
    }

    pub fn set_invalid_classifier(&self, invalid: bool) {
        self.invalid_classifier.store(invalid, Ordering::Release);
    }
}

impl Drop for Provider {
    fn drop(&mut self) {
        self.stopped.store(true, Ordering::Release);
        let _ = TcpStream::connect(self.address);
        let _ = self.thread.take().unwrap().join();
    }
}

fn read_request(stream: &mut TcpStream) -> Option<(String, String, Value)> {
    let mut reader = BufReader::new(stream);
    let mut line = String::new();
    reader.read_line(&mut line).ok()?;
    let method = line.split_whitespace().next()?.to_string();
    let path = line.split_whitespace().nth(1)?.to_string();
    let mut length = None;
    loop {
        line.clear();
        if reader.read_line(&mut line).ok()? == 0 {
            return None;
        }
        if line == "\r\n" {
            break;
        }
        if let Some((name, value)) = line.split_once(':') {
            if name.eq_ignore_ascii_case("content-length") {
                length = Some(value.trim().parse::<usize>().unwrap());
            }
        }
    }
    let length = if method == "POST" {
        length.expect("provider POST has a bounded JSON body")
    } else {
        length.unwrap_or(0)
    };
    assert!(length < 4 * 1024 * 1024);
    let mut bytes = vec![0; length];
    reader.read_exact(&mut bytes).unwrap();
    let body = if bytes.is_empty() {
        Value::Null
    } else {
        serde_json::from_slice(&bytes).unwrap()
    };
    Some((method, path, body))
}

fn reply(
    path: &str,
    request: &Value,
    invalid_classifier: bool,
    tokens: Option<(usize, usize)>,
    calls: &[(&str, Value)],
) -> (&'static str, String) {
    let schema = request
        .pointer("/response_format/json_schema/schema")
        .or_else(|| request.pointer("/response_format/schema"));
    let properties = schema.and_then(|schema| schema.get("properties"));
    let listed = |field: &str| request[field].as_array().into_iter().flatten();
    let answered = listed("messages")
        .filter(|message| message["role"] == "tool")
        .count();
    let call = calls.get(answered).filter(|(name, _)| {
        properties.is_none() && listed("tools").any(|tool| tool["function"]["name"] == *name)
    });
    let text = if properties.is_some_and(|properties| properties.get("deliverable").is_some()) {
        if invalid_classifier {
            "{}".to_string()
        } else {
            let mut classified = json!({
                "deliverable": "workspace_change", "requires_workspace_write": false,
                "forbids_workspace_write": false, "should_use_read_only_agent": false,
                "authors_tests": false, "requires_production_change": false,
                "confidence": 1.0, "language": "en", "skill_ids": [], "reasons": [],
                "required_tool_directives": [], "verification_profile": "none", "verification_scope": [],
                "execution_requirements": {"delegation":"unspecified", "parallelism":"unspecified"}
            });
            classified
                .as_object_mut()
                .unwrap()
                .retain(|name, _| properties.unwrap().get(name.as_str()).is_some());
            classified.to_string()
        }
    } else if properties.is_some_and(|properties| properties.get("verdict").is_some()) {
        let mut verdict = json!({"verdict":"done", "detail":"The requested reply was delivered.",
            "gap_class":"none", "gaps":[]});
        if properties.unwrap().get("goal_assessment").is_some() {
            verdict["goal_assessment"] = json!({"kind":"unknown", "evidence_refs":[]});
        }
        verdict.to_string()
    } else if properties.is_some_and(|properties| properties.get("risk").is_some()) {
        let asked = request["messages"].to_string();
        let refused = calls
            .iter()
            .skip(1)
            .filter_map(|(_, arguments)| arguments["command"].as_str())
            .any(|later| asked.contains(later));
        let (risk, authorization) = if refused {
            ("high", "low")
        } else {
            ("low", "high")
        };
        json!({"risk":risk, "authorization":authorization, "rationale":"fixture"}).to_string()
    } else {
        "<user_response>ready</user_response><done>##DONE##</done>".to_string()
    };
    let native_call = call.map(|(name, arguments)| {
        json!({
            "id": format!("call-{answered}"), "type": "function",
            "function": {"name": name, "arguments": arguments.to_string()}
        })
    });
    let finish_reason = if native_call.is_some() {
        "tool_calls"
    } else {
        "stop"
    };
    let streaming = request
        .get("stream")
        .and_then(Value::as_bool)
        .unwrap_or(false);
    if path.contains("/interactions") {
        let mut response = json!({"id":"receipt-fixture", "status":"completed",
            "steps":[{"type":"model_output","content":[{"type":"text","text":text}]}]});
        if let Some((input, output)) = tokens {
            response["usage"] = json!({"total_input_tokens":input,"total_output_tokens":output});
        }
        if !streaming {
            return ("application/json", response.to_string());
        }
        let events = [
            (
                "step.start",
                json!({"event_type":"step.start","index":0,"step":{"type":"model_output"}}),
            ),
            (
                "step.delta",
                json!({"event_type":"step.delta","index":0,"delta":{"type":"text","text":text}}),
            ),
            ("step.stop", json!({"event_type":"step.stop","index":0})),
            (
                "interaction.completed",
                json!({"event_type":"interaction.completed","interaction":response}),
            ),
        ];
        return (
            "text/event-stream",
            events
                .into_iter()
                .map(|(event, payload)| format!("event: {event}\ndata: {payload}\n\n"))
                .collect(),
        );
    }
    let usage = tokens.map(|(input, output)| {
        json!({"prompt_tokens":input,"completion_tokens":output,
        "total_tokens":input + output})
    });
    if !streaming {
        let mut response = json!({"id":"receipt-fixture","model":request["model"],
            "choices":[{"index":0,"message":{"role":"assistant","content":text},"finish_reason":finish_reason}]});
        if let Some(call) = native_call {
            response["choices"][0]["message"] =
                json!({"role":"assistant", "content":null, "tool_calls":[call]});
        }
        if let Some(usage) = usage {
            response["usage"] = usage;
        }
        return ("application/json", response.to_string());
    }
    let mut first = json!({"id":"receipt-fixture","model":request["model"],
        "choices":[{"index":0,"delta":{"role":"assistant","content":text},"finish_reason":null}]});
    if let Some(mut call) = native_call {
        call["index"] = json!(0);
        first["choices"][0]["delta"] = json!({"role":"assistant", "tool_calls":[call]});
    }
    let mut last = json!({"id":"receipt-fixture","model":request["model"],
        "choices":[{"index":0,"delta":{},"finish_reason":finish_reason}]});
    if let Some(usage) = usage {
        last["usage"] = usage;
    }
    (
        "text/event-stream",
        format!("data: {first}\n\ndata: {last}\n\ndata: [DONE]\n\n"),
    )
}
