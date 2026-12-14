//! The `.burin/` self-ignoring invariant is a git outcome, not a string.
//!
//! Asserting that the generated marker *contains* `!skills/**` proves nothing:
//! git refuses to re-include a path whose parent directory is excluded, so the
//! two-line `!dir/` + `!dir/**` form is load-bearing and easy to break. These
//! tests ask git itself, in a repo that never added a `.burin/` rule of its own
//! — the situation the marker exists for.

use std::path::Path;

use burin_tui_util::burin_dir;
use burin_tui_util::test_env::isolated_git;

fn git(args: &[&str], cwd: &Path) -> Option<bool> {
    let status = std::process::Command::new("git")
        .args(args)
        .current_dir(cwd)
        .status();
    match status {
        Ok(status) => Some(status.success()),
        // No git on this machine: the invariant is unobservable, not violated.
        Err(_) => None,
    }
}

#[test]
fn agent_state_is_ignored_and_shared_context_stays_trackable() {
    // git here answers from configuration, so the developer's own must not
    // reach it: a global core.excludesFile or attributes path changes the
    // answer this test reads as the marker's.
    let _git = isolated_git();
    let temp = tempfile::tempdir().expect("tempdir");
    let root = temp.path();
    let Some(true) = git(&["init", "-q"], root) else {
        eprintln!("skipping: git unavailable");
        return;
    };
    burin_dir::ensure_project_burin_dir(root).expect("ensure");

    let ignored = [
        ".gitignore",
        "conversations/session.ndjson",
        "agents/agent-a.presence.json",
        "cache/llm.sqlite",
        "receipts/harnpack-demo.json",
        // The nested-checkout case: a managed worktree is a whole repo.
        "worktrees/pr-monitor/pr-1/src/main.rs",
        "personas/state/run.json",
        "personas/oncall_captain/events.ndjson",
    ];
    let trackable = [
        "mcp.json",
        "lessons.md",
        "settings.json",
        "rules.md",
        "skills/ship/SKILL.md",
        "commands/deploy.md",
        "personas/oncall_captain.toml",
    ];

    for relative in ignored {
        let path = format!(".burin/{relative}");
        assert_eq!(
            git(&["check-ignore", "-q", &path], root),
            Some(true),
            "{path} must stay out of git status"
        );
    }
    for relative in trackable {
        let path = format!(".burin/{relative}");
        assert_eq!(
            git(&["check-ignore", "-q", &path], root),
            Some(false),
            "{path} is shared context a team commits"
        );
    }

    let status = std::process::Command::new("git")
        .args(["status", "--porcelain", "--untracked-files=all"])
        .current_dir(root)
        .output()
        .expect("git status");
    assert!(status.status.success());
    assert!(
        status.stdout.is_empty(),
        "the generated marker must not dirty a new project"
    );

    // An already-tracked marker remains the repository's file. Ignore rules
    // must not remove it from the index or conceal subsequent edits.
    assert_eq!(git(&["add", "-f", ".burin/.gitignore"], root), Some(true));
    burin_dir::ensure_project_burin_dir(root).expect("ensure tracked marker");
    assert_eq!(
        git(&["check-ignore", "-q", ".burin/.gitignore"], root),
        Some(false)
    );
    assert_eq!(
        git(&["ls-files", "--error-unmatch", ".burin/.gitignore"], root),
        Some(true)
    );
}

#[test]
fn canonical_writer_keeps_shared_signal_policy_visible() {
    let _git = isolated_git();
    let temp = tempfile::tempdir().expect("tempdir");
    let root = temp.path();
    assert_eq!(git(&["init", "-q"], root), Some(true));
    let directory = root.join(".burin");
    std::fs::create_dir(&directory).expect("project state directory");
    std::fs::write(
        directory.join(".gitignore"),
        format!("{}\n*\n", burin_dir::marker_header()),
    )
    .expect("stale generated marker");
    std::fs::write(directory.join("signals.json"), "{\"monitors\":{}}\n")
        .expect("shared signal policy");
    std::fs::write(directory.join("private-user-note.json"), "private\n")
        .expect("unknown private artifact");
    assert_eq!(git(&["add", "-f", ".burin/signals.json"], root), Some(true));
    assert_eq!(
        git(
            &["check-ignore", "--no-index", "-q", ".burin/signals.json"],
            root
        ),
        Some(true),
        "the stale marker must actually conceal the tracked policy"
    );

    burin_dir::ensure_project_burin_dir(root).expect("refresh generated marker");

    assert_eq!(
        git(
            &["check-ignore", "--no-index", "-q", ".burin/signals.json"],
            root
        ),
        Some(false),
        "the canonical writer must expose shared signal policy to project-aware tools"
    );
    assert_eq!(
        git(
            &["ls-files", "--error-unmatch", ".burin/signals.json"],
            root
        ),
        Some(true),
        "refreshing the marker must preserve the tracked policy"
    );
    assert_eq!(
        git(
            &["check-ignore", "-q", ".burin/private-user-note.json"],
            root
        ),
        Some(true),
        "unclassified private artifacts must remain ignored"
    );
}

/// Two hosts render this file, so a comment binding them is not enough.
///
/// The IDE (`BurinArtifactCatalog.burinGitignoreContents`) and the TUI
/// (`burin_dir::gitignore_contents`) each build the marker from the same
/// catalog. If their output ever differs by one byte, both recognize the
/// other's file as their own stale marker and rewrite it — so a user running
/// both would see `.burin/.gitignore` flip on every session. A checked-in
/// golden is the shared referent: this test and
/// `BurinArtifactCatalogTests.testRendererMatchesTheSharedGolden` assert
/// against the same bytes, so a divergence fails on whichever side moved.
///
/// Regenerate after a catalog change:
/// `BURIN_UPDATE_GOLDEN=1 cargo test -p burin-tui-util --test burin_dir_git_semantics`
#[test]
fn rendered_marker_matches_the_shared_golden() {
    let golden = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../Sources/BurinCore/Resources/burin-artifact-catalog.gitignore");
    let rendered = burin_dir::gitignore_contents();

    if std::env::var_os("BURIN_UPDATE_GOLDEN").is_some() {
        std::fs::write(&golden, &rendered).expect("write golden");
        return;
    }

    let expected = std::fs::read_to_string(&golden).expect("read golden");
    assert_eq!(
        rendered, expected,
        "the generated marker drifted from the golden both hosts share"
    );
}
