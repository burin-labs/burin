//! Event-driven project-config watcher (bc#5379 follow-up).
//!
//! bc#5379 moved the project-rules subtree walk (AGENTS.md / CLAUDE.md /
//! .cursorrules / .burin/rules.md / .cursor/rules/*.mdc — up to ~4000 dirs,
//! ~2s on a large monorepo) into a session-stable bootstrap cache so it runs
//! once per session instead of once per turn. The tradeoff: a mid-session edit
//! to an instruction file was not seen until the next session, because nothing
//! invalidated the cache.
//!
//! `session_stable_blocks` already folds a host-supplied `project_config_seq`
//! into its cache key. This module supplies it for the interactive TUI: a
//! recursive filesystem watcher over the project root bumps
//! [`HostSessionControls::bump_project_config_seq`] whenever an instruction
//! file changes, so the next turn re-walks. The watcher is event-driven (no
//! per-turn filesystem cost), so the performance win bc#5379 bought is
//! preserved.
//!
//! Scope tradeoff: on macOS/Windows the recommended watcher is a native,
//! recursive, cheap OS facility (FSEvents / ReadDirectoryChangesW). On Linux
//! `notify` emulates recursion by adding one inotify watch per directory, so a
//! very large tree raises the kernel watch count; if the watcher cannot be
//! created (e.g. `max_user_watches` exhausted) we degrade silently to the
//! pre-wiring behavior (no bump; edits apply next session) — never a hard
//! failure. Events are filtered to instruction basenames, so ordinary file
//! churn (including the noisy `.burin` conversation/sqlite writes) never bumps.

use std::path::{Component, Path};

use burin_tui_host::HostSessionControls;
// Leading `::` forces the external `notify` filesystem-watcher crate, not this
// crate's local `notify` module (the desktop-toast helper).
use ::notify::{RecommendedWatcher, RecursiveMode, Watcher};

/// Directory names never worth treating as instruction-file sources — VCS,
/// dependency, and build-output trees. Mirrors the Swift watcher's excluded
/// set. `.burin` is deliberately NOT excluded: `.burin/rules.md` is an
/// instruction file, and the basename filter already ignores the noisy
/// `.burin` siblings (per-conversation JSON/NDJSON, `events.sqlite`) because
/// none of them match an instruction basename.
const EXCLUDED_DIRS: &[&str] = &[
    ".git",
    "node_modules",
    ".build",
    "build",
    "dist",
    "target",
    "__pycache__",
    ".venv",
    "venv",
    ".mypy_cache",
    "Pods",
    "DerivedData",
    ".swiftpm",
    ".cache",
];

/// Whether `path` is a project agent-instruction file the bootstrap subtree
/// walk reads. `AGENTS.md` / `CLAUDE.md` count at any depth (the walk is
/// hierarchical); `.cursorrules` counts anywhere; `rules.md` only under a
/// `.burin` directory; and `*.mdc` only under a `.cursor/rules` directory. A
/// path inside an excluded VCS/dependency/build directory never counts, so an
/// instruction-named file vendored under `node_modules/` cannot spuriously
/// bump. Over-matching is harmless (an extra re-walk yields the same rules at
/// low cost); under-matching would serve stale rules, so the filter biases
/// toward catching.
pub fn is_instruction_path(path: &Path) -> bool {
    let mut components = path.components().filter_map(|component| match component {
        Component::Normal(name) => name.to_str(),
        _ => None,
    });
    // Walk the components once, tracking the previous two directory names so
    // `.burin/rules.md` and `.cursor/rules/*.mdc` are recognized by ancestry
    // without a second pass, and any excluded directory anywhere disqualifies.
    let mut prev: Option<&str> = None;
    let mut prev_prev: Option<&str> = None;
    let mut file_name: Option<&str> = None;
    for name in components.by_ref() {
        if EXCLUDED_DIRS.contains(&name) {
            return false;
        }
        prev_prev = prev;
        prev = file_name;
        file_name = Some(name);
    }
    let Some(name) = file_name else {
        return false;
    };
    match name {
        "AGENTS.md" | "CLAUDE.md" | ".cursorrules" => true,
        "rules.md" => prev == Some(".burin"),
        _ => name.ends_with(".mdc") && prev == Some("rules") && prev_prev == Some(".cursor"),
    }
}

fn is_project_instruction_path(project_root: &Path, path: &Path) -> bool {
    path.strip_prefix(project_root)
        .is_ok_and(is_instruction_path)
}

/// Spawn a recursive filesystem watcher over `project_root` that bumps
/// `controls`' `project_config_seq` whenever a project instruction file
/// changes on disk. Returns the watcher handle, which the caller MUST keep
/// alive for the life of the session — dropping it stops watching. Returns
/// `None` (degrading silently to the no-bump, next-session behavior) when the
/// watcher cannot be created or cannot watch the root; the watcher is a
/// best-effort freshness optimization, never a correctness dependency.
#[must_use]
pub fn spawn_project_config_watcher(
    project_root: &Path,
    controls: HostSessionControls,
) -> Option<RecommendedWatcher> {
    spawn_project_config_watcher_with_signal(project_root, controls, || {}, |_| {})
}

fn spawn_project_config_watcher_with_signal(
    project_root: &Path,
    controls: HostSessionControls,
    signal: impl Fn() + Send + 'static,
    observe: impl Fn(&notify::Result<notify::Event>) + Send + 'static,
) -> Option<RecommendedWatcher> {
    // Exclusions belong to the project subtree, not its host ancestors. A
    // project inside a cache/build directory still owns its instruction files.
    let project_root = project_root.canonicalize().ok()?;
    let watched_root = project_root.clone();
    let mut watcher = notify::recommended_watcher(move |event: notify::Result<notify::Event>| {
        observe(&event);
        let Ok(event) = event else {
            return;
        };
        if event
            .paths
            .iter()
            .any(|path| is_project_instruction_path(&project_root, path))
        {
            controls.bump_project_config_seq();
            signal();
        }
    })
    .ok()?;
    watcher
        .watch(&watched_root, RecursiveMode::Recursive)
        .ok()?;
    Some(watcher)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;

    fn p(s: &str) -> PathBuf {
        PathBuf::from(s)
    }

    #[test]
    fn excludes_project_descendants_without_excluding_host_ancestors() {
        let root = p("/host/.cache/build/target/project");
        let own_file = root.join("AGENTS.md");
        assert!(
            !is_instruction_path(&own_file),
            "unscoped filter negative control"
        );
        assert!(is_project_instruction_path(&root, &own_file));
        assert!(is_project_instruction_path(
            &root,
            &root.join("src/CLAUDE.md")
        ));
        assert!(!is_project_instruction_path(
            &root,
            &root.join("target/AGENTS.md")
        ));
        assert!(!is_project_instruction_path(
            &root,
            &p("/other/project/AGENTS.md")
        ));
    }

    #[test]
    fn matches_root_and_nested_agent_files() {
        assert!(is_instruction_path(&p("/proj/AGENTS.md")));
        assert!(is_instruction_path(&p("/proj/CLAUDE.md")));
        assert!(is_instruction_path(&p("/proj/sub/dir/AGENTS.md")));
        assert!(is_instruction_path(&p("/proj/sub/dir/CLAUDE.md")));
        assert!(is_instruction_path(&p("/proj/.cursorrules")));
    }

    #[test]
    fn matches_burin_rules_and_cursor_mdc_only_in_place() {
        assert!(is_instruction_path(&p("/proj/.burin/rules.md")));
        assert!(is_instruction_path(&p("/proj/.cursor/rules/style.mdc")));
        // rules.md outside .burin is not an instruction file.
        assert!(!is_instruction_path(&p("/proj/docs/rules.md")));
        // .mdc outside .cursor/rules is not an instruction file.
        assert!(!is_instruction_path(&p("/proj/.cursor/style.mdc")));
        assert!(!is_instruction_path(&p("/proj/notes/style.mdc")));
    }

    #[test]
    fn ignores_noisy_and_vendored_paths() {
        // Noisy .burin siblings never match (basename filter).
        assert!(!is_instruction_path(&p("/proj/.harn/session-store.sqlite")));
        assert!(!is_instruction_path(&p("/proj/.burin/events.sqlite")));
        // Instruction-named files vendored under excluded dirs never bump.
        assert!(!is_instruction_path(&p("/proj/node_modules/pkg/AGENTS.md")));
        assert!(!is_instruction_path(&p("/proj/target/debug/CLAUDE.md")));
        assert!(!is_instruction_path(&p("/proj/.git/CLAUDE.md")));
        // Unrelated files never match.
        assert!(!is_instruction_path(&p("/proj/src/main.rs")));
        assert!(!is_instruction_path(&p("/proj/README.md")));
    }

    #[test]
    fn watcher_bumps_seq_when_instruction_file_changes() {
        use std::collections::VecDeque;
        use std::sync::mpsc;
        use std::sync::{Arc, Mutex};
        use std::time::Duration;

        let dir = tempfile::tempdir().unwrap();
        let controls = HostSessionControls::default();
        assert_eq!(controls.project_config_seq(), 0);
        let (watcher_fired_tx, watcher_fired_rx) = mpsc::channel();
        let callbacks = Arc::new(Mutex::new(VecDeque::new()));
        let observations = callbacks.clone();

        let _watcher = spawn_project_config_watcher_with_signal(
            dir.path(),
            controls.clone(),
            move || {
                watcher_fired_tx
                    .send(())
                    .expect("watcher signal receiver should remain alive")
            },
            move |event| {
                let observation = match event {
                    Ok(event) => format!(
                        "kind={:?} rescan={} paths={:?}",
                        event.kind,
                        event.need_rescan(),
                        event.paths.iter().take(16).collect::<Vec<_>>()
                    ),
                    Err(error) => {
                        let kind = format!("{:?}", error.kind);
                        format!(
                            "error={kind} paths={:?}",
                            error.paths.iter().take(16).collect::<Vec<_>>()
                        )
                    }
                };
                let mut observations = observations.lock().unwrap();
                if observations.len() == 16 {
                    observations.pop_front();
                }
                observations.push_back(observation);
            },
        )
        .expect("watcher should start on a tempdir");

        // No instruction file exists before registration, so a queued setup
        // event cannot satisfy the observed-write control.
        // Write the instruction file and wait for the event callback itself.
        // FSEvents starts its stream asynchronously, so an edit made right after
        // `watch` returns can precede the stream and never be reported; one
        // missed write timed this test out on a CI mini (PR run 37017739862,
        // 876 of 877 passing). Each attempt makes a fresh edit and waits for
        // the callback, so the test waits on an observed event, never on a
        // fixed sleep, and still fails if no edit is ever reported.
        let observed = (1..=6).any(|attempt| {
            std::fs::write(dir.path().join("AGENTS.md"), format!("edit {attempt}")).unwrap();
            watcher_fired_rx
                .recv_timeout(Duration::from_secs(5))
                .is_ok()
        });
        eprintln!(
            "instruction watcher: root={:?} resolved={:?} observed={observed} callbacks={:?}",
            dir.path(),
            dir.path().canonicalize(),
            callbacks.lock().unwrap(),
        );
        assert!(
            observed,
            "expected a watcher signal after AGENTS.md edits; root={:?} resolved={:?} callbacks={:?}",
            dir.path(),
            dir.path().canonicalize(),
            callbacks.lock().unwrap(),
        );

        assert!(
            controls.project_config_seq() >= 1,
            "expected project_config_seq to bump after an AGENTS.md edit"
        );
    }
}
