//! Burin lists a project's files in the prompt by itself. A protected file
//! appears there by name only, whatever format the provider takes.

mod common;
#[allow(dead_code)] // Other tests check its receipts and failures.
#[path = "support/reasoning_provider.rs"]
mod reasoning_provider;

use std::path::{Path, PathBuf};

// Without it, a run inside this test program can start no Git.
burin_tui_engine::process_guardian_test_fixture!();

const KEPT: &str = "made-up-value-nobody-uses";

fn write_project(project: &Path, rules: bool, env_file: impl Fn(&Path)) {
    std::fs::write(project.join(".gitignore"), ".burin/\n.harn/\n").unwrap();
    std::fs::write(project.join("main.rs"), "fn main() {}\n").unwrap();
    if rules {
        std::fs::write(project.join("plan.txt"), format!("{KEPT}\n")).unwrap();
        std::fs::create_dir(project.join(".burin")).unwrap();
        std::fs::write(
            project.join(".burin/permission-policy.json"),
            r#"{"rules":[{"id":"plan","action":"deny","match":{"path":"**/plan*"}}]}"#,
        )
        .unwrap();
    }
    for arguments in [
        vec!["init", "-q"],
        vec!["add", "-A"],
        vec![
            "-c",
            "user.name=t",
            "-c",
            "user.email=t@t.test",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-qm",
            "base",
        ],
    ] {
        let status = std::process::Command::new("git")
            .args(&arguments)
            .current_dir(project)
            .status()
            .unwrap();
        assert!(status.success(), "git {arguments:?}");
    }
    // Git lists it, because nobody thought of ignoring it.
    env_file(&project.join(".env"));
}

/// Every request of one real run. With `neighbours`, the overview also lists
/// what lies beside the file that the check names, ignored or not.
fn requests(project: &Path, model: &str, neighbours: bool) -> Vec<serde_json::Value> {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start(false);
    let host_config = provider.host_config(project).to_string_lossy().into_owned();
    let flags = project.join(".burin-user/test-flags.json");
    std::fs::create_dir_all(flags.parent().unwrap()).unwrap();
    let switch = if neighbours { "on" } else { "off" };
    let text = serde_json::json!({"agent.goal_scoped_context": switch}).to_string();
    std::fs::write(&flags, text).unwrap();
    let (stdout, code) = common::run_headless_with_env(
        project,
        &[
            "--print-json",
            "agent",
            "--model",
            model,
            "--verify-command",
            "test -s main.rs",
            "--approve",
            "auto",
            "--trust-workspace",
            "--no-web",
            "--needs-link",
            "false",
            "--timeout",
            common::AGENT_TEST_TIMEOUT_SECONDS,
            "--inactivity-timeout",
            common::AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
            "--task",
            "Read main.rs and reply with the single word ready.",
        ],
        None,
        &[
            ("GROQ_BASE_URL", format!("{}/groq/v1", provider.root())),
            ("GEMINI_BASE_URL", provider.root()),
            ("HARN_HOST_PROVIDERS_CONFIG", host_config.clone()),
            ("HARN_PROVIDERS_CONFIG", host_config),
            ("GROQ_API_KEY", "synthetic-loopback-fixture".into()),
            ("GEMINI_API_KEY", "synthetic-loopback-fixture".into()),
            ("BURIN_CACHE_DISABLE", "1".into()),
            (
                "BURIN_FLAGS_LOCAL_FILE",
                flags.to_string_lossy().into_owned(),
            ),
        ],
    );
    assert_eq!(code, 0, "{stdout}");
    provider.requests()
}

/// Saves a caption of the project folder, as an earlier run would have.
fn save_caption(project: &Path) {
    let folder = project.join(".harn/metadata/burin_3Apath_blurb");
    std::fs::create_dir_all(&folder).unwrap();
    let shard = serde_json::json!({
        "version": 1,
        "namespace": "burin:path_blurb",
        "backend": "filesystem",
        "generatedAt": 0.0,
        "entries": {".": {"path": ".", "kind": "dir", "blurb": KEPT, "provenance": "model"}},
        "files": {},
    });
    std::fs::write(folder.join("entries.json"), shard.to_string()).unwrap();
}

/// Asks for captions of `paths` and returns what the provider received.
fn caption_requests(
    project: &Path,
    provider: &reasoning_provider::Provider,
    paths: serde_json::Value,
) -> String {
    let before = provider.requests().len();
    let outcome = burin_tui_headless::engine_driver::run_pipeline_once(
        project.to_str().unwrap(),
        common::bundled_pipelines_dir()
            .join("infra/model-path-blurbs.harn")
            .to_string_lossy()
            .into_owned(),
        "",
        serde_json::json!({
            "paths": paths,
            "repository_above": false,
            "settings": {
                "enabled": true,
                "model": "groq:openai/gpt-oss-120b",
                "daily_spend_cap_usd": 1.0,
            },
            "budget_status": "reserved",
        }),
        // The mode in which the Mac app starts every pipeline.
        Some("code"),
        std::time::Duration::from_secs(30),
        std::time::Duration::from_secs(60),
    );
    let sent = serde_json::to_string(&provider.requests()[before..]).unwrap();
    assert!(provider.requests().len() > before, "{outcome:?}");
    sent
}

/// Asks for captions of a picture, its folder and every file in it. The
/// picture's request names its neighbours, the folder's request its entries.
fn assert_captions_leave_files_out(
    project: &Path,
    provider: &reasoning_provider::Provider,
    repository: bool,
) {
    let folder = if repository { "tracked" } else { "plain" };
    let files = [
        ".env",
        ".hidden-notes",
        "deploy.key",
        "entwürfe.md",
        "ignored-notes.md",
        "logo.png",
        "open.md",
        "plan.txt",
    ];
    std::fs::create_dir(project.join(folder)).unwrap();
    for name in files {
        std::fs::write(project.join(folder).join(name), format!("{KEPT} {name}\n")).unwrap();
    }
    std::fs::write(project.join(folder).join("open.md"), "short\n").unwrap();
    if repository {
        std::fs::write(
            project.join(".gitignore"),
            "ignored-notes.md\nentwürfe.md\n",
        )
        .unwrap();
        for arguments in [
            vec!["init", "-q"],
            vec!["add", "-f", "tracked/.env", "tracked/deploy.key"],
        ] {
            let status = std::process::Command::new("git")
                .args(&arguments)
                .current_dir(project)
                .status()
                .unwrap();
            assert!(status.success(), "git {arguments:?}");
        }
    }
    let mut paths = vec![serde_json::json!({"path": folder, "kind": "dir"})];
    for name in files {
        paths.push(serde_json::json!({"path": format!("{folder}/{name}"), "kind": "file"}));
    }
    let sent = caption_requests(project, provider, paths.into());
    for name in ["logo.png", "open.md"] {
        assert!(sent.contains(name), "{folder}: control, {name} is sent");
    }
    for name in [".env", "deploy.key", "plan.txt"] {
        assert!(!sent.contains(name), "{folder}: {name}");
    }
    // Only a repository can say what it ignores, and that a hidden file is not.
    assert_eq!(sent.contains(".hidden-notes"), repository, "{folder}");
    for name in ["ignored-notes.md", "entwürfe.md"] {
        assert_eq!(sent.contains(name), !repository, "{folder}: {name}");
    }
}

#[test]
fn text_saved_under_other_rules_never_reaches_a_request() {
    let folder = tempfile::tempdir().unwrap();
    let project = folder.path().canonicalize().unwrap();
    std::fs::write(project.join("main.rs"), "fn main() {}\n").unwrap();
    burin_tui_util::workspace_trust::declare_trusted_for_run(project.to_str().unwrap());

    let _providers =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let environment = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_HOME",
        "BURIN_SKIP_KEYCHAIN",
        "GROQ_API_KEY",
        "GROQ_BASE_URL",
        "HARN_PROJECT_ROOT",
        "HARN_PROVIDERS_CONFIG",
        "HARN_HOST_PROVIDERS_CONFIG",
        "HARN_STATE_DIR",
    ]);
    // One stand-in for all runs: the process reads its address only once.
    let provider = reasoning_provider::Provider::start(false);
    let config = provider.host_config(&project);
    // Holds the person's consent to online models. Without it, nothing is sent.
    let home = common::provision_hermetic_burin_home(&project);
    environment.set("BURIN_HOME", &home);
    environment.set("BURIN_SKIP_KEYCHAIN", "1");
    environment.set("GROQ_API_KEY", "synthetic-loopback-fixture");
    environment.set("GROQ_BASE_URL", format!("{}/groq/v1", provider.root()));
    environment.set("HARN_PROJECT_ROOT", &project);
    environment.set("HARN_PROVIDERS_CONFIG", &config);
    environment.set("HARN_HOST_PROVIDERS_CONFIG", &config);
    burin_tui_engine::declare_sandbox_profile_for_host(&home);

    let sends_it = || {
        save_caption(&project);
        let main = serde_json::json!([{"path": "main.rs", "kind": "file"}]);
        caption_requests(&project, &provider, main).contains(KEPT)
    };
    assert!(!sends_it(), "saved before the format had a version");
    assert!(sends_it(), "control: text saved under these rules is used");
    std::fs::create_dir_all(project.join(".burin")).unwrap();
    std::fs::write(
        project.join(".burin/permission-policy.json"),
        r#"{"rules":[{"id":"plan","action":"deny","match":{"path":"**/plan*"}}]}"#,
    )
    .unwrap();
    assert!(!sends_it(), "saved before the rules changed");
    assert_captions_leave_files_out(&project, &provider, false);
    assert_captions_leave_files_out(&project, &provider, true);
}

/// Files of the run that hold the text, other than the two that started with it.
fn kept_copies(folder: &Path) -> Vec<PathBuf> {
    let mut found = Vec::new();
    for entry in std::fs::read_dir(folder).into_iter().flatten().flatten() {
        let path = entry.path();
        let kind = entry.file_type().unwrap();
        if kind.is_dir() {
            found.extend(kept_copies(&path));
        } else if kind.is_file()
            && !["plan.txt", ".env"].contains(&entry.file_name().to_str().unwrap_or_default())
            && std::fs::read(&path).is_ok_and(|bytes| {
                bytes
                    .windows(KEPT.len())
                    .any(|part| part == KEPT.as_bytes())
            })
        {
            found.push(path);
        }
    }
    found
}

/// Whether Git ignores the key file, and whether the overview lists neighbours.
#[derive(Clone, Copy, PartialEq)]
enum KeyFile {
    Listed,
    Ignored,
    IgnoredButBeside,
}

fn assert_kept_out(rules: bool, key_file: KeyFile, env_file: impl Fn(&Path), model: &str) {
    let folder = tempfile::tempdir().unwrap();
    let project = folder.path();
    write_project(project, rules, env_file);
    if key_file != KeyFile::Listed {
        let list = project.join(".gitignore");
        let names = std::fs::read_to_string(&list).unwrap();
        std::fs::write(list, format!("{names}.env\n")).unwrap();
    }
    let requests = requests(project, model, key_file == KeyFile::IgnoredButBeside);
    let sent = serde_json::to_string(&requests).unwrap();
    // The overview did reach the model.
    assert!(sent.contains("main.rs ("), "no overview in the requests");
    assert_eq!(
        sent.contains(".env ("),
        key_file != KeyFile::Ignored,
        "the name of the key file"
    );
    assert_eq!(sent.contains("plan.txt"), rules);
    let copies = kept_copies(project);
    assert!(
        !sent.contains(KEPT) && copies.is_empty(),
        "in a request: {}; kept in: {copies:?}",
        sent.contains(KEPT)
    );
}

#[test]
fn a_protected_file_is_only_a_name_in_every_request() {
    let write_key = |path: &Path| std::fs::write(path, format!("API_KEY={KEPT}\n")).unwrap();
    for model in ["groq/openai/gpt-oss-120b", "gemini/gemini-3.6-flash"] {
        assert_kept_out(true, KeyFile::Listed, write_key, model);
    }
    for key_file in [KeyFile::Ignored, KeyFile::IgnoredButBeside] {
        assert_kept_out(false, key_file, write_key, "groq/openai/gpt-oss-120b");
    }
}

/// A guard: this also held before protected files were kept out. The key file
/// is the only protected one here, and the built-in list covers it.
#[cfg(unix)]
#[test]
fn a_link_to_a_key_file_outside_the_project_stays_only_a_name() {
    let outside = tempfile::tempdir().unwrap();
    let target = outside.path().join("keys");
    std::fs::write(&target, format!("API_KEY={KEPT}\n")).unwrap();
    assert_kept_out(
        false,
        KeyFile::Listed,
        |path| std::os::unix::fs::symlink(&target, path).unwrap(),
        "groq/openai/gpt-oss-120b",
    );
}
