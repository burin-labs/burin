//! Every child Burin starts itself is either built by `repo_command` or named
//! here with the reason it may inherit Burin's whole environment (bc#9611).
//!
//! Burin's environment may hold the user's raw provider keys. A raw
//! `Command::new` hands all of it to the child, so a raw spawn of a project's
//! own code (a lifecycle command, a language server, a `pnpm` script) lets that
//! code read the keys. `burin_tui_util::repo_command::repo_command` is the one
//! constructor that withholds them. This audit scans the product crates and
//! fails on a raw constructor outside the files listed below, or on more raw
//! constructors in a listed file than it is allowed.
//!
//! Children an agent session starts go through Harn's session funnel and are
//! audited there. Test code is not audited: `tests/` trees, `tests.rs`,
//! `*_tests.rs`, `test_support*.rs`, and everything from an inline
//! `#[cfg(...test...)] mod` to the end of its file.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

/// Crates that are developer tooling, not the shipped product.
const UNAUDITED_CRATES: &[&str] = &["testkit", "xtask"];

/// Files allowed raw spawns, with the count each may hold and why its children
/// may inherit Burin's environment.
const ALLOWED_RAW_SPAWNS: &[(&str, usize, &str)] = &[
    (
        "util/src/repo_command.rs",
        2,
        "the funnel: builds project children without provider credentials, and the \
         harn children Burin trusts with them (HarnBinary::command)",
    ),
    // Burin's own process controls.
    ("app/src/process_supervisor.rs", 4, "kill and taskkill"),
    (
        "util/src/test_env.rs",
        1,
        "test support: the burin a test starts, with saved credentials closed",
    ),
    (
        "util/src/harn_driver/workspace_service.rs",
        1,
        "kill of a Burin-owned child",
    ),
    (
        "headless/src/subcommands/agent_server/serve.rs",
        2,
        "the current Burin executable hosts the API and needs its provider environment; \
         taskkill stops that owned server child",
    ),
    (
        "app/src/core/app/mod.rs",
        3,
        "open, xdg-open or start for a URL",
    ),
    (
        "util/src/notification_delivery.rs",
        1,
        "afplay notification sound",
    ),
    (
        "host/src/workers.rs",
        1,
        "the current Burin executable runs a worker agent, which calls models and needs \
         its provider environment",
    ),
    ("util/src/local_ollama.rs", 1, "the user's installed ollama"),
    // The person's own commands: they run with the person's own environment.
    (
        "app/src/core/actions/bang.rs",
        2,
        "a `!command` the person typed",
    ),
    ("app/src/core/actions/editor.rs", 1, "the person's $EDITOR"),
    (
        "app/src/commands/tool_calls.rs",
        1,
        "the person's BURIN_TUI_OPEN_COMMAND",
    ),
];

/// Files that run project code and must build every child with `repo_command`.
/// A `harn` binary is started only through `HarnBinary::command`, which builds a
/// project-supplied one the same way; no file may construct one raw.
const REPO_CODE_SPAWNERS: &[&str] = &[
    "util/src/project_git.rs",
    "util/src/review_repo_context.rs",
    "util/src/github_context.rs",
    "util/src/worktree_lifecycle.rs",
    "util/src/local_llama_server.rs",
    "util/src/harn_driver/binary.rs",
    "host/src/pr_monitor.rs",
    "host/src/lsp_client.rs",
    "app/src/startup_cli.rs",
    "app/src/portal.rs",
];

#[test]
fn every_burin_spawn_of_project_code_withholds_provider_credentials() {
    let tui_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("util sits in the TUI workspace");
    let mut actual = BTreeMap::new();
    let mut crates: Vec<_> = fs::read_dir(tui_root)
        .expect("read TUI workspace")
        .map(|entry| entry.expect("dir entry").path())
        .filter(|path| path.join("src").is_dir())
        .collect();
    crates.sort();
    for krate in crates {
        let name = krate.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if UNAUDITED_CRATES.contains(&name) {
            continue;
        }
        scan(&krate.join("src"), tui_root, &mut actual);
    }
    assert!(
        actual.get("util/src/repo_command.rs") == Some(&2),
        "the audit did not find the funnel's own constructor; the scan is broken: {actual:?}"
    );

    let allowed: BTreeMap<&str, usize> = ALLOWED_RAW_SPAWNS
        .iter()
        .map(|(path, count, _)| (*path, *count))
        .collect();
    let mut failures = Vec::new();
    for (path, count) in &actual {
        match allowed.get(path.as_str()) {
            None => failures.push(format!(
                "{path}: {count} raw Command::new; build a child that runs project code with \
                 burin_tui_util::repo_command::repo_command, or list the file here with the \
                 reason its child may inherit provider credentials"
            )),
            Some(expected) if count > expected => failures.push(format!(
                "{path}: {count} raw Command::new, {expected} allowed"
            )),
            Some(_) => {}
        }
    }
    for (path, expected, _) in ALLOWED_RAW_SPAWNS {
        let found = actual.get(*path).copied().unwrap_or(0);
        if found < *expected {
            failures.push(format!(
                "{path}: allowance of {expected} is stale, found {found}; lower it"
            ));
        }
    }
    for path in REPO_CODE_SPAWNERS {
        let source = fs::read_to_string(tui_root.join(path))
            .unwrap_or_else(|error| panic!("read {path}: {error}"));
        if !source.contains("repo_command(") {
            failures.push(format!(
                "{path}: runs project code but never calls repo_command"
            ));
        }
        if actual.contains_key(*path) {
            failures.push(format!(
                "{path}: runs project code through a raw Command::new"
            ));
        }
    }
    assert!(failures.is_empty(), "{}", failures.join("\n"));
}

/// A folder that is not trusted yet is read-only, and `project_git` is the one
/// place that knows how to run Git there.
#[test]
fn every_git_call_goes_through_project_git() {
    let tui_root = Path::new(env!("CARGO_MANIFEST_DIR"))
        .parent()
        .expect("util sits in the TUI workspace");
    let mut found = BTreeMap::new();
    for entry in fs::read_dir(tui_root).expect("read TUI workspace") {
        let krate = entry.expect("dir entry").path();
        let name = krate.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if krate.join("src").is_dir() && !UNAUDITED_CRATES.contains(&name) {
            scan_with(&krate.join("src"), tui_root, &git_constructors, &mut found);
        }
    }
    // Tool vocabulary, which starts nothing.
    found.retain(|path, _| !path.ends_with("_generated.rs"));
    assert_eq!(
        found,
        BTreeMap::from([
            ("util/src/project_git.rs".to_string(), 3),
            // Its one launcher applies `limit_project_git`.
            ("util/src/review_repo_context.rs".to_string(), 6),
        ]),
        "build a Git call with burin_tui_util::project_git"
    );
}

/// Counts the program name itself, so a helper that is handed it is found too.
fn git_constructors(source: &str) -> usize {
    production_lines(source)
        .map(|line| line.matches("\"git\"").count())
        .sum()
}

fn scan(dir: &Path, root: &Path, out: &mut BTreeMap<String, usize>) {
    scan_with(dir, root, &raw_spawns, out);
}

fn scan_with(
    dir: &Path,
    root: &Path,
    count_in: &dyn Fn(&str) -> usize,
    out: &mut BTreeMap<String, usize>,
) {
    let mut entries: Vec<_> = fs::read_dir(dir)
        .unwrap_or_else(|error| panic!("read {}: {error}", dir.display()))
        .map(|entry| entry.expect("dir entry").path())
        .collect();
    entries.sort();
    for path in entries {
        let name = path.file_name().and_then(|n| n.to_str()).unwrap_or("");
        if path.is_dir() {
            if name != "tests" {
                scan_with(&path, root, count_in, out);
            }
            continue;
        }
        if !name.ends_with(".rs")
            || name == "tests.rs"
            || name.ends_with("_tests.rs")
            || name.starts_with("test_support")
        {
            continue;
        }
        let source = fs::read_to_string(&path).expect("read source");
        let count = count_in(&source);
        if count > 0 {
            let relative = path
                .strip_prefix(root)
                .expect("under the TUI root")
                .to_string_lossy()
                .replace('\\', "/");
            out.insert(relative, count);
        }
    }
}

fn raw_spawns(source: &str) -> usize {
    production_lines(source)
        .map(|line| line.matches("Command::new(").count())
        .sum()
}

/// The lines before the first inline test module, without comments.
fn production_lines(source: &str) -> impl Iterator<Item = &str> {
    let lines: Vec<&str> = source.lines().collect();
    let end = (0..lines.len())
        .find(|index| {
            let line = lines[*index].trim();
            line.starts_with("#[cfg(")
                && line.contains("test")
                && lines
                    .get(index + 1)
                    .is_some_and(|next| is_mod_declaration(next.trim()))
        })
        .unwrap_or(lines.len());
    lines
        .into_iter()
        .take(end)
        .filter(|line| !line.trim().starts_with("//"))
}

fn is_mod_declaration(line: &str) -> bool {
    let line = line
        .strip_prefix("pub(crate) ")
        .or_else(|| line.strip_prefix("pub "))
        .unwrap_or(line);
    line.starts_with("mod ")
}
