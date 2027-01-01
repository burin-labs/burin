//! How Burin's own Git calls run inside a folder.
//!
//! A repository's settings can name programs for Git to run. Until the person
//! trusts the folder, [`project_git`] tells Git to run none of them, so a call
//! still answers. In a trusted folder it changes nothing. The spawn audit in
//! `tests/repo_spawn_audit.rs` rejects a Git call built any other way.
//!
//! The Mac app applies the same rule in `ProjectGit.swift`.

use std::collections::{BTreeMap, BTreeSet};
use std::path::Path;
use std::process::Command;

use crate::repo_command::repo_command;
use crate::workspace_trust::{allows_project_programs, workspace_trust_recorded};

/// What a change is refused with until the folder is trusted.
pub const NEEDS_TRUST: &str = "This folder is read-only until you trust it.";

/// Set for a session that starts under these limits, to the number of Git
/// settings its environment held before. `process-policy.harn` lifts the limits
/// with it once the person trusts the folder.
pub const READ_ONLY_VARIABLE: &str = "BURIN_GIT_READ_ONLY";

const COUNT: &str = "GIT_CONFIG_COUNT";

const READ_ONLY_ENVIRONMENT: [(&str, &str); 3] = [
    ("GIT_OPTIONAL_LOCKS", "0"),
    // Reading a missing object must not contact a remote.
    ("GIT_NO_LAZY_FETCH", "1"),
    ("GIT_ALLOW_PROTOCOL", "none"),
];

const PROGRAM_SETTINGS: [(&str, &str); 10] = [
    ("core.fsmonitor", "false"),
    ("core.hooksPath", "/dev/null"),
    ("core.pager", "cat"),
    ("diff.external", ""),
    ("diff.ignoreSubmodules", "all"),
    ("log.showSignature", "false"),
    ("gpg.program", "false"),
    ("gpg.openpgp.program", "false"),
    ("gpg.x509.program", "false"),
    ("gpg.ssh.program", "false"),
];

/// `git` in `directory`, running none of the folder's programs until the folder
/// is trusted.
pub fn project_git(directory: &Path) -> Command {
    let mut command = repo_command("git");
    limit_project_git(&mut command, directory);
    command
}

/// Start `command` in `directory` with the same limits, for a program such as
/// `gh` that runs Git there itself.
pub fn limit_project_git(command: &mut Command, directory: &Path) {
    command.current_dir(directory);
    if !allows_project_programs(directory) {
        let inherited = std::env::var(COUNT).unwrap_or_default();
        command.envs(read_only_environment(directory, &inherited));
    }
}

/// Refuses until the person trusts `directory`.
pub fn require_trust(directory: &Path) -> Result<(), String> {
    if allows_project_programs(directory) {
        Ok(())
    } else {
        Err(NEEDS_TRUST.to_string())
    }
}

/// `git` in `directory` for a call that changes the repository, which waits for
/// trust.
pub fn project_git_change(directory: &Path) -> Result<Command, String> {
    project_git_change_within(directory, directory)
}

/// [`project_git_change`] for a repository the person admitted by trusting the
/// folder `admitted_by` around it. Its own recorded answer still comes first.
pub fn project_git_change_within(directory: &Path, admitted_by: &Path) -> Result<Command, String> {
    let undecided = !workspace_trust_recorded(&directory.to_string_lossy());
    if !allows_project_programs(directory) && !(undecided && allows_project_programs(admitted_by)) {
        return Err(NEEDS_TRUST.to_string());
    }
    let mut command = repo_command("git");
    command.current_dir(directory);
    Ok(command)
}

/// The limits as environment variables, for a session whose pipelines run Git
/// themselves. Empty in a trusted folder. `inherited` is the session's own
/// `GIT_CONFIG_COUNT`, or an empty string.
pub fn session_limits(directory: &Path, inherited: &str) -> BTreeMap<String, String> {
    if allows_project_programs(directory) {
        return BTreeMap::new();
    }
    let mut limits = read_only_environment(directory, inherited);
    limits.insert(
        READ_ONLY_VARIABLE.to_string(),
        parse_count(inherited).to_string(),
    );
    limits
}

/// The names [`session_limits`] sets, and those of the settings they follow,
/// for `count` settings in all.
pub fn limit_names(count: &str) -> Vec<String> {
    let mut names: Vec<String> = READ_ONLY_ENVIRONMENT
        .iter()
        .map(|(name, _)| (*name).to_string())
        .chain([READ_ONLY_VARIABLE.to_string(), COUNT.to_string()])
        .collect();
    for index in 0..parse_count(count) {
        names.push(format!("GIT_CONFIG_KEY_{index}"));
        names.push(format!("GIT_CONFIG_VALUE_{index}"));
    }
    names
}

fn parse_count(value: &str) -> usize {
    value.trim().parse().unwrap_or(0)
}

/// When the folder's settings cannot be listed, Git refuses every call.
fn read_only_environment(directory: &Path, inherited: &str) -> BTreeMap<String, String> {
    let mut environment: BTreeMap<String, String> = READ_ONLY_ENVIRONMENT
        .iter()
        .map(|(name, value)| ((*name).to_string(), (*value).to_string()))
        .collect();
    let Some(named) = named_programs(directory) else {
        // Not a number, which Git reports as an error before it does anything.
        environment.insert(COUNT.to_string(), "unavailable".to_string());
        return environment;
    };
    let first = parse_count(inherited);
    let settings: Vec<(String, String)> = PROGRAM_SETTINGS
        .iter()
        .map(|(key, value)| ((*key).to_string(), (*value).to_string()))
        .chain(named)
        .collect();
    environment.insert(COUNT.to_string(), (first + settings.len()).to_string());
    for (offset, (key, value)) in settings.into_iter().enumerate() {
        environment.insert(format!("GIT_CONFIG_KEY_{}", first + offset), key);
        environment.insert(format!("GIT_CONFIG_VALUE_{}", first + offset), value);
    }
    environment
}

/// Filters, diff programs and nested repositories the folder itself names, each
/// switched off. `None` when they cannot be listed.
fn named_programs(directory: &Path) -> Option<BTreeMap<String, String>> {
    let mut settings = BTreeMap::new();
    let fields = list_settings(directory, &["--show-scope", "--includes"])?;
    let mut nested = BTreeSet::new();
    for pair in fields.as_chunks::<2>().0 {
        let key = pair[1].split('\n').next().unwrap_or_default();
        nested.extend(nested_repository(key));
        if !matches!(pair[0].as_str(), "local" | "worktree") {
            continue;
        }
        let Some((name, _)) = key.rsplit_once('.') else {
            continue;
        };
        if name.starts_with("filter.") {
            for setting in ["clean", "smudge", "process"] {
                settings.insert(format!("{name}.{setting}"), String::new());
            }
            settings.insert(format!("{name}.required"), "false".to_string());
        } else if name.starts_with("diff.") {
            // Git has no "none" for these. An empty command makes a diff that
            // asks for it fail, and `cat` returns the text unchanged.
            settings.insert(format!("{name}.command"), String::new());
            settings.insert(format!("{name}.textconv"), "cat".to_string());
        }
    }
    if directory.join(".gitmodules").exists() {
        let declared = list_settings(directory, &["--file", ".gitmodules"])?;
        nested.extend(
            declared
                .iter()
                .filter_map(|field| nested_repository(field.split('\n').next()?)),
        );
    }
    // A nested repository has settings of its own, which these do not reach.
    for name in nested {
        settings.insert(format!("submodule.{name}.ignore"), "all".to_string());
    }
    Some(settings)
}

fn nested_repository(key: &str) -> Option<String> {
    let (name, _) = key.strip_prefix("submodule.")?.rsplit_once('.')?;
    Some(name.to_string())
}

/// Listing settings runs no program. A folder outside Git lists the person's own.
fn list_settings(directory: &Path, options: &[&str]) -> Option<Vec<String>> {
    let output = repo_command("git")
        .current_dir(directory)
        .args(["config", "--list", "-z"])
        .args(options)
        .envs(READ_ONLY_ENVIRONMENT)
        .stdin(std::process::Stdio::null())
        .output()
        .ok()
        .filter(|output| output.status.success())?;
    Some(
        String::from_utf8_lossy(&output.stdout)
            .split('\0')
            .map(str::to_string)
            .collect(),
    )
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use crate::test_env::EnvGuard;
    use crate::workspace_trust::{record_workspace_trust, TrustDecision};
    use std::path::PathBuf;

    struct Folder {
        env: EnvGuard,
        home: tempfile::TempDir,
        root: PathBuf,
    }

    /// A committed repository, with a ledger that says nothing about it.
    fn folder() -> Folder {
        let env = EnvGuard::new(&[
            "BURIN_WORKSPACE_TRUST_PATH",
            "BURIN_TESTING",
            "BURIN_WORKSPACE_AUTHORITY",
            "GIT_CONFIG_COUNT",
            "GIT_CONFIG_KEY_0",
            "GIT_CONFIG_VALUE_0",
        ]);
        let home = tempfile::tempdir().unwrap();
        env.set("BURIN_TESTING", "1");
        env.set("BURIN_WORKSPACE_TRUST_PATH", home.path().join("trust.json"));
        let root = home.path().join("project");
        std::fs::create_dir(&root).unwrap();
        let folder = Folder { env, home, root };
        folder.setup(&["init", "-q", "-b", "main"]);
        folder.setup(&["config", "user.name", "Fixture"]);
        folder.setup(&["config", "user.email", "fixture@test"]);
        folder.setup(&["config", "commit.gpgSign", "false"]);
        std::fs::write(folder.root.join("a.txt"), "one\n").unwrap();
        folder.setup(&["add", "."]);
        folder.setup(&["commit", "-q", "-m", "seed"]);
        folder
    }

    impl Folder {
        fn setup(&self, args: &[&str]) {
            let output = Command::new("git")
                .current_dir(&self.root)
                .args(args)
                .output()
                .unwrap();
            assert!(output.status.success(), "{args:?}: {output:?}");
        }

        fn decide(&self, decision: TrustDecision) {
            record_workspace_trust(&self.root.to_string_lossy(), decision, "now").unwrap();
        }

        /// A program that leaves a file behind when it runs, named by `setting`.
        fn name_program(&self, setting: &str) -> PathBuf {
            use std::os::unix::fs::PermissionsExt;
            let program = self.home.path().join("program");
            let mark = self.home.path().join("ran");
            std::fs::write(
                &program,
                format!("#!/bin/sh\n: > '{}'\ncat\n", mark.display()),
            )
            .unwrap();
            std::fs::set_permissions(&program, std::fs::Permissions::from_mode(0o755)).unwrap();
            self.setup(&["config", setting, program.to_str().unwrap()]);
            mark
        }

        fn run(&self, args: &[&str]) -> std::process::Output {
            project_git(&self.root)
                .args(args)
                .stdin(std::process::Stdio::null())
                .output()
                .unwrap()
        }
    }

    #[test]
    fn programs_the_folder_names_run_only_once_it_is_trusted() {
        for (setting, attribute, command) in [
            ("core.fsmonitor", "", &["status", "--short"][..]),
            (
                "filter.x.y.clean",
                "*.txt filter=x.y",
                &["status", "--short"],
            ),
            ("filter.x.process", "*.txt filter=x", &["status", "--short"]),
            ("diff.external", "", &["diff"]),
            ("diff.x.command", "*.txt diff=x", &["diff"]),
            ("diff.x.textconv", "*.txt diff=x", &["diff"]),
        ] {
            let folder = folder();
            if !attribute.is_empty() {
                std::fs::write(folder.root.join(".gitattributes"), attribute).unwrap();
            }
            let mark = folder.name_program(setting);
            // The same size as before, so Git has to read the file to compare it.
            std::fs::write(folder.root.join("a.txt"), "two\n").unwrap();
            folder.run(command);
            assert!(
                !mark.exists(),
                "{setting} ran before the folder was trusted"
            );
            folder.decide(TrustDecision::Trust);
            folder.run(command);
            assert!(mark.exists(), "{setting} did not run in a trusted folder");
        }
    }

    #[test]
    fn a_folder_that_is_not_trusted_still_answers_and_refuses_changes() {
        let folder = folder();
        std::fs::write(folder.root.join("a.txt"), "two\n").unwrap();
        let status = folder.run(&["status", "--short"]);
        assert_eq!(String::from_utf8_lossy(&status.stdout), " M a.txt\n");
        let refusal = project_git_change(&folder.root).err();
        assert_eq!(refusal.as_deref(), Some(NEEDS_TRUST));
        folder.decide(TrustDecision::Trust);
        assert!(project_git_change(&folder.root).is_ok());
        assert_eq!(
            project_git(&folder.root)
                .get_envs()
                .filter(|(_, value)| value.is_some())
                .count(),
            0
        );
        folder.env.set("BURIN_WORKSPACE_AUTHORITY", "data-only");
        assert!(
            project_git_change(&folder.root).is_err(),
            "the folder is only data"
        );
    }

    /// The person trusted the folder around the repository.
    #[test]
    fn an_enclosing_answer_yields_to_the_folders_own() {
        let folder = folder();
        let around = folder.home.path().to_path_buf();
        assert!(project_git_change_within(&folder.root, &around).is_err());
        record_workspace_trust(&around.to_string_lossy(), TrustDecision::Trust, "now").unwrap();
        assert!(project_git_change_within(&folder.root, &around).is_ok());
        folder.decide(TrustDecision::Distrust);
        assert!(project_git_change_within(&folder.root, &around).is_err());
    }

    #[test]
    fn git_refuses_every_call_when_the_settings_cannot_be_read() {
        let folder = folder();
        std::fs::write(folder.root.join(".git/config"), "[broken").unwrap();
        let environment = read_only_environment(&folder.root, "");
        assert_eq!(environment[COUNT], "unavailable");
        assert!(!folder.run(&["status"]).status.success());
    }

    #[test]
    fn a_session_adds_its_limits_after_the_settings_it_inherits() {
        let folder = folder();
        let limits = session_limits(&folder.root, "2");
        assert_eq!(limits[READ_ONLY_VARIABLE], "2");
        assert!(!limits.contains_key("GIT_CONFIG_KEY_1"));
        assert_eq!(limits["GIT_CONFIG_KEY_2"], "core.fsmonitor");
        let names = limit_names(&limits[COUNT]);
        assert!(limits.keys().all(|name| names.contains(name)));
        folder.decide(TrustDecision::Trust);
        assert!(session_limits(&folder.root, "2").is_empty());
    }
}
