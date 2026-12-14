//! Host-presentational workspace startup facts.
//!
//! The environment DIAGNOSIS (verify-tool probes, declared-vs-installed
//! runtime versions, uninstalled dependencies, mined setup recommendations)
//! moved into the shared Harn implementation at
//! `Sources/BurinCore/Resources/pipelines/lib/host/env-diagnose.harn`,
//! available through the `workspace/env.harn diagnose` action. This module
//! keeps only the two host-side presentation probes the TUI surfaces in its
//! own UI at startup: a missing build manifest and a dirty git checkout.

use std::path::{Path, PathBuf};
use std::process::Command;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct StartupGrounding {
    pub user_messages: Vec<String>,
    pub model_message: String,
}

pub fn startup_advisory(project_root: &Path) -> StartupGrounding {
    let mut user_messages = Vec::new();
    let mut model_lines = Vec::new();

    if !has_recognizable_manifest(project_root) {
        let message = format!(
            "Burin could not find a build file at {}. You can still chat, but automatic build and test suggestions may be less precise. If this is the wrong folder, reopen the folder that contains Package.swift, package.json, Cargo.toml, pyproject.toml, go.mod, or another build file.",
            project_root.display()
        );
        user_messages.push(message.clone());
        model_lines.push(format!("- {message}"));
    }

    // Probe the agent pipelines at BOOT rather than letting the missing-pipeline
    // failure surface only on the first message. Resolves exactly the entry file
    // the runtime will run (`resolve_pipeline`), so the warning matches what a
    // turn would actually fail on.
    if let Some(message) = missing_pipeline_message(&resolved_pipeline_entry(project_root)) {
        user_messages.push(message.clone());
        model_lines.push(format!("- {message}"));
    }

    if let Some(message) =
        burin_tui_util::legacy_env::deprecation_notice(burin_tui_util::legacy_env::migrated_names())
    {
        user_messages.push(message);
    }

    let dirty = dirty_git_status_lines(project_root);
    if !dirty.is_empty() {
        let path_word = if dirty.len() == 1 { "path" } else { "paths" };
        let message = format!(
            "This session starts from a dirty Git checkout ({} changed {path_word}).",
            dirty.len()
        );
        user_messages.push(message.clone());
        model_lines.push(format!(
            "- {message} Treat pre-existing changes as user work unless the task explicitly says otherwise."
        ));
    }

    let model_message = if model_lines.is_empty() {
        String::new()
    } else {
        format!("Workspace startup advisory:\n{}", model_lines.join("\n"))
    };
    StartupGrounding {
        user_messages,
        model_message,
    }
}

/// The absolute pipeline entry file (`.../mode/auto.harn`) the runtime resolves
/// for `project_root`, via the same [`burin_tui_util::paths::resolve_pipeline`]
/// precedence the engine uses (`BURIN_PIPELINE`/`BURIN_PIPELINE_DIR`, then the
/// install/checkout tree). Kept separate from [`missing_pipeline_message`] so the
/// message logic is unit-testable without depending on the ambient install.
fn resolved_pipeline_entry(project_root: &Path) -> PathBuf {
    PathBuf::from(burin_tui_util::paths::resolve_pipeline(
        &project_root.to_string_lossy(),
    ))
}

/// A boot warning when the resolved agent-pipeline entry file is absent. `None`
/// when it exists (the healthy path). Agent turns cannot run without it, so this
/// is surfaced immediately at startup instead of on the first prompt.
fn missing_pipeline_message(pipeline_entry: &Path) -> Option<String> {
    if pipeline_entry.is_file() {
        return None;
    }
    Some(format!(
        "Burin could not find its agent pipelines (expected {}). You can still open the app, but agent turns will fail until the pipelines are found. Set BURIN_PIPELINE_DIR to the pipelines root (the folder that holds mode/auto.harn), or run from a burin-code checkout.",
        pipeline_entry.display()
    ))
}

fn has_recognizable_manifest(project_root: &Path) -> bool {
    [
        ".git",
        "package.json",
        "Cargo.toml",
        "Package.swift",
        "pyproject.toml",
        "setup.py",
        "go.mod",
        "Gemfile",
        "composer.json",
        "pom.xml",
        "build.gradle",
        "mix.exs",
        "harn.toml",
        ".harn-version",
        "Makefile",
        "CMakeLists.txt",
    ]
    .into_iter()
    .any(|manifest| project_root.join(manifest).exists())
}

/// Non-Anglosphere determinism: git output is string-parsed, so a user with a
/// localized shell locale (e.g. git-l10n German messages) would break the
/// parsers. Force a neutral English message locale WITHOUT forcing ASCII
/// CTYPE: drop LC_ALL, pin LC_MESSAGES=C. We leave LANG/CTYPE to inherit
/// UTF-8.
fn force_english_message_locale(command: &mut Command) {
    command.env_remove("LC_ALL").env("LC_MESSAGES", "C");
}

fn dirty_git_status_lines(project_root: &Path) -> Vec<String> {
    let mut command = burin_tui_util::repo_command::repo_command("git");
    command
        .arg("-C")
        .arg(project_root)
        .arg("status")
        .arg("--short");
    force_english_message_locale(&mut command);
    let Ok(output) = command.output() else {
        return Vec::new();
    };
    if !output.status.success() {
        return Vec::new();
    }
    String::from_utf8_lossy(&output.stdout)
        .lines()
        .map(str::trim)
        .filter(|line| !line.is_empty())
        .map(str::to_string)
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn missing_pipeline_message_warns_only_when_entry_absent() {
        let dir = tempfile::tempdir().unwrap();
        let present = dir.path().join("mode").join("auto.harn");
        std::fs::create_dir_all(present.parent().unwrap()).unwrap();
        std::fs::write(&present, b"mode auto {}\n").unwrap();
        assert!(missing_pipeline_message(&present).is_none());

        let absent = dir.path().join("missing").join("mode").join("auto.harn");
        let message = missing_pipeline_message(&absent).expect("warning for absent entry");
        assert!(message.contains("could not find its agent pipelines"));
        assert!(message.contains("BURIN_PIPELINE_DIR"));
    }
}
