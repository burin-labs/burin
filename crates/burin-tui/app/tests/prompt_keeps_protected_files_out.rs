//! Burin lists a project's files in the prompt by itself. A protected file
//! appears there by name only, whatever format the provider takes.

mod common;
#[allow(dead_code)] // Other tests check its receipts and failures.
#[path = "support/reasoning_provider.rs"]
mod reasoning_provider;

use std::path::{Path, PathBuf};

const KEPT: &str = "made-up-value-nobody-uses";

fn write_project(project: &Path, rules: bool, env_file: impl Fn(&Path)) {
    std::fs::write(project.join(".gitignore"), ".env\n.burin/\n.harn/\n").unwrap();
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
    env_file(&project.join(".env"));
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
}

/// Every request of one real run whose task names a file beside `.env`.
fn requests(project: &Path, model: &str) -> Vec<serde_json::Value> {
    let _environment =
        reasoning_provider::isolate_provider_environment(&common::bundled_pipelines_dir());
    let provider = reasoning_provider::Provider::start(false);
    let host_config = provider.host_config(project).to_string_lossy().into_owned();
    let (stdout, code) = common::run_headless_with_env(
        project,
        &[
            "--print-json",
            "agent",
            "--model",
            model,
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
        ],
    );
    assert_eq!(code, 0, "{stdout}");
    provider.requests()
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

fn assert_kept_out(rules: bool, env_file: impl Fn(&Path), model: &str) {
    let folder = tempfile::tempdir().unwrap();
    let project = folder.path();
    write_project(project, rules, env_file);
    let requests = requests(project, model);
    let sent = serde_json::to_string(&requests).unwrap();
    // The overview did reach the model, with both names in it.
    for name in ["main.rs", ".env ("] {
        assert!(sent.contains(name), "{name} is missing from the requests");
    }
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
    for model in ["groq/openai/gpt-oss-120b", "gemini/gemini-3.6-flash"] {
        assert_kept_out(
            true,
            |path| std::fs::write(path, format!("API_KEY={KEPT}\n")).unwrap(),
            model,
        );
    }
}

#[cfg(unix)]
#[test]
fn a_link_to_a_key_file_outside_the_project_is_only_a_name_too() {
    let outside = tempfile::tempdir().unwrap();
    let target = outside.path().join("keys");
    std::fs::write(&target, format!("API_KEY={KEPT}\n")).unwrap();
    // Without a policy file, the built-in list applies.
    for rules in [true, false] {
        assert_kept_out(
            rules,
            |path| std::os::unix::fs::symlink(&target, path).unwrap(),
            "groq/openai/gpt-oss-120b",
        );
    }
}
