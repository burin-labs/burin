//! A chat's name and its notification summary are written by the chat's own
//! model, or by nobody. Two stand-in servers and the pinned Harn: one server is
//! the chat's, the other belongs to a cloud provider with a made-up key.

use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

use burin_tui_engine::{ChannelTransport, EngineConfig, ModelChildCapability};
use burin_tui_util::notification_config::{NotificationChannels, NotificationEvent};
use burin_tui_util::notification_delivery::resolve_summary_message;
use burin_tui_util::session_title::generate_title;
use burin_tui_util::session_title_config::SessionTitleConfig;
use burin_tui_util::test_env::EnvGuard;
use serde_json::{json, Value};

use super::{apply_render_event, chunk, App};
use crate::core::events::{finish_turn, TurnOutcome};

const CHAT: (&str, &str) = ("mlx", "chat-model");
/// A provider whose address the catalog lets a variable replace. Without that,
/// the made-up key would go to the real one.
const CLOUD: (&str, &str) = ("together", "Qwen/Qwen3-235B-A22B-Instruct-2507-tput");
const NAME: &str = "Parser overview";
const HEADLINE: &str = "Parser overview is ready";

struct Server {
    child: Child,
    endpoint: String,
    receipt: std::path::PathBuf,
}

impl Server {
    /// Answers with a name and a summary in turn.
    fn start(root: &Path, label: &str, model: &str) -> Self {
        let answer = |content: Value| {
            json!({"model": model, "response": {
                "id": "stand-in", "object": "chat.completion", "model": model,
                "choices": [{"index": 0, "finish_reason": "stop",
                    "message": {"role": "assistant", "content": content.to_string()}}],
                "usage": {"prompt_tokens": 3, "completion_tokens": 2, "total_tokens": 5}
            }})
        };
        let plan = root.join(format!("{label}-plan.json"));
        let name = answer(json!({"title": NAME}));
        let headline = answer(json!({"headline": HEADLINE, "urgency": "normal"}));
        let answers = json!([name, headline, name, headline]);
        std::fs::write(&plan, answers.to_string()).unwrap();
        let receipt = root.join(format!("{label}-requests.json"));
        let mut child = Command::new(if cfg!(windows) { "python" } else { "python3" })
            .arg(
                Path::new(env!("CARGO_MANIFEST_DIR"))
                    .join("../../../Tests/Fixtures/privacy-model-server.py"),
            )
            .arg(&receipt)
            .arg(std::process::id().to_string())
            .arg(&plan)
            .stdout(Stdio::piped())
            .spawn()
            .expect("start a stand-in model server");
        let mut endpoint = String::new();
        std::io::BufRead::read_line(
            &mut std::io::BufReader::new(child.stdout.take().unwrap()),
            &mut endpoint,
        )
        .expect("read the listening address");
        let endpoint = endpoint.trim().to_string();
        assert!(endpoint.starts_with("http://127.0.0.1:"));
        Self {
            child,
            endpoint,
            receipt,
        }
    }

    fn requests(&self) -> usize {
        let requests: Vec<String> =
            serde_json::from_slice(&std::fs::read(&self.receipt).unwrap()).unwrap();
        requests.len()
    }
}

impl Drop for Server {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn name(
    root: &str,
    route: Option<(&str, &str)>,
    children: &ModelChildCapability,
) -> Option<String> {
    generate_title(
        root,
        "chat",
        "Explain how the parser works",
        None,
        &SessionTitleConfig::default(),
        route,
        Some(children),
    )
    .unwrap_or_else(|failure| {
        eprintln!("no name: {}", failure.diagnostic());
        None
    })
}

fn summary(root: &str, route: Option<(&str, &str)>, children: &ModelChildCapability) -> String {
    let event = NotificationEvent::TurnComplete;
    let detail = Some("The parser reads tokens.");
    resolve_summary_message(
        root,
        event,
        "project",
        "",
        detail,
        "auto",
        route,
        Some(children),
    )
    .0
    .body
}

#[test]
fn names_and_summaries_ask_only_the_chats_own_model() {
    let resources =
        Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../Sources/BurinCore/Resources");
    let harn = resources.join("bin/harn");
    if !harn.is_file() {
        burin_tui_util::test_skip::emit_test_skip(
            "names_and_summaries_ask_only_the_chats_own_model",
            "harn_not_fetched",
        );
        return;
    }
    let env = EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_EVAL_ENV_FILE",
        "BURIN_HARN_BINARY",
        "BURIN_PIPELINE_DIR",
        "BURIN_SKIP_KEYCHAIN",
        "HARN_STATE_DIR",
        "HARN_PROJECT_ROOT",
        "HARN_HOST_PROVIDERS_CONFIG",
        "HARN_PROVIDERS_CONFIG",
        "LOCAL_LLM_BASE_URL",
        "LOCAL_LLM_MODEL",
        "MLX_BASE_URL",
        "OLLAMA_HOST",
        "TOGETHER_AI_API_KEY",
        "TOGETHER_AI_BASE_URL",
    ]);
    let home = tempfile::tempdir().unwrap();
    let folder = tempfile::tempdir().unwrap();
    let servers = tempfile::tempdir().unwrap();
    let project = folder.path().canonicalize().unwrap();
    let chat = Server::start(servers.path(), "chat", CHAT.1);
    let cloud = Server::start(servers.path(), "cloud", CLOUD.1);
    let privacy =
        json!({"privacy": {"inferenceReach": "anyHosted", "allowTrainingDiscounts": true}});
    std::fs::write(home.path().join("config.json"), privacy.to_string()).unwrap();
    std::fs::write(home.path().join("empty.env"), "").unwrap();
    // The app starts with Burin's own provider file. Harn's privacy check knows
    // a cloud provider only at the address in its settings, so a second file
    // names the stand-in's.
    let providers = home.path().join("providers.toml");
    let cloud_address = format!("{}/v1", cloud.endpoint);
    std::fs::write(
        &providers,
        format!("[providers.{}]\nbase_url = \"{cloud_address}\"\n", CLOUD.0),
    )
    .unwrap();
    env.set("BURIN_HOME", home.path());
    env.set("BURIN_EVAL_ENV_FILE", home.path().join("empty.env"));
    env.set("BURIN_HARN_BINARY", &harn);
    env.set("BURIN_PIPELINE_DIR", resources.join("pipelines"));
    env.set("BURIN_SKIP_KEYCHAIN", "1");
    env.set("HARN_STATE_DIR", project.join(".harn"));
    env.set("HARN_PROJECT_ROOT", &project);
    env.set(
        "HARN_HOST_PROVIDERS_CONFIG",
        resources.join("providers.toml"),
    );
    env.set("HARN_PROVIDERS_CONFIG", &providers);
    env.set("MLX_BASE_URL", &chat.endpoint);
    env.set("OLLAMA_HOST", "http://127.0.0.1:9");
    env.set("TOGETHER_AI_API_KEY", "made-up-key");
    env.set("TOGETHER_AI_BASE_URL", &cloud_address);
    let root = project.to_str().unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(root);
    let engine =
        ChannelTransport::spawn_with_config(None, EngineConfig::default().with_project_root(root))
            .unwrap();
    let children = engine.model_child_capability().expect("a local engine");

    // A chat on the cloud provider does reach its stand-in, so the zeros below
    // mean something.
    let cloud_name = name(root, Some(CLOUD), &children);
    assert_eq!((chat.requests(), cloud.requests()), (0, 1));
    assert_eq!(cloud_name.as_deref(), Some(NAME));
    let asked = || (chat.requests(), cloud.requests() - 1);

    // No model for the chat: nobody is asked. Then a chat on a local server
    // other than Ollama: only that server is. Every step is recorded before the
    // first check, so a failure shows who was asked at each one.
    let steps = [
        (name(root, None, &children), asked()),
        (Some(summary(root, None, &children)), asked()),
        (name(root, Some(CHAT), &children), asked()),
        (Some(summary(root, Some(CHAT), &children)), asked()),
    ];
    assert_eq!(
        steps.clone().map(|(_, asked)| asked),
        [(0, 0), (0, 0), (1, 0), (2, 0)]
    );
    let [no_name, plain, name_of_chat, headline] = steps.map(|(text, _)| text);
    assert_eq!(no_name, None);
    assert_ne!(plain.as_deref(), Some(HEADLINE));
    assert_eq!(name_of_chat.as_deref(), Some(NAME));
    assert_eq!(headline.as_deref(), Some(HEADLINE));

    // Two turns of the app run on the local server, and each time the picker
    // moves to the cloud provider before the turn ends. The first turn names the
    // chat, the second has its summary written.
    let mut app = App::new_with_project_root(root);
    app.session_id = Some("s1".into());
    app.settings_config_path = Some(home.path().join("config.json"));
    app.model_children = Some(children.clone());
    app.notification_config.only_when_unfocused = false;
    app.notification_config.summary.enabled = true;
    app.notification_config.channels = NotificationChannels {
        desktop: false,
        sound: false,
        bell: false,
    };
    let (transport, _requests) = ChannelTransport::for_test();
    for (notify, expected) in [(false, (3, 0)), (true, (4, 0))] {
        let before = asked();
        app.notification_config.enabled = notify;
        let controls = app.host_session_controls.clone();
        controls.set_selected_model(CHAT.0, CHAT.1, 128_000, None);
        app.submit_text(&transport, "Explain how the parser works")
            .unwrap();
        assert!(app.is_turn_active());
        apply_render_event(&mut app, &chunk("The parser reads tokens."));
        controls.set_selected_model(CLOUD.0, CLOUD.1, 128_000, None);
        finish_turn(&mut app, TurnOutcome::Completed);
        let deadline = Instant::now() + Duration::from_secs(60);
        while asked() == before && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(50));
        }
        assert_eq!(asked(), expected, "notify: {notify}");
    }
}
