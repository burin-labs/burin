use super::super::{record_derived_workspace_trust_at, workspace_trust_record_at, DerivedTrust};
use super::*;
use std::fs;
use tempfile::TempDir;

const NOW: &str = "2026-11-10T00:00:00Z";

struct FakeHome {
    _dir: TempDir,
    home: PathBuf,
    ledger: PathBuf,
}

impl FakeHome {
    fn new() -> Self {
        let dir = TempDir::new().unwrap();
        let home = dunce::canonicalize(dir.path()).unwrap().join("home");
        fs::create_dir(&home).unwrap();
        let ledger = dir.path().join("workspace-trust.json");
        Self {
            _dir: dir,
            home,
            ledger,
        }
    }

    fn repo(&self, rel: &str) -> PathBuf {
        let path = self.home.join(rel);
        fs::create_dir_all(path.join(".git")).unwrap();
        path
    }

    fn dir(&self, rel: &str) -> PathBuf {
        let path = self.home.join(rel);
        fs::create_dir_all(&path).unwrap();
        path
    }

    fn home(&self) -> Option<&Path> {
        Some(&self.home)
    }

    fn consented(&self) -> Vec<PathBuf> {
        consented_folders_at(&self.ledger, self.home())
    }
}

#[test]
fn discovery_lists_main_checkouts_and_never_a_personal_or_hidden_folder() {
    let fx = FakeHome::new();
    let a = fx.repo("projects/a");
    let b = fx.repo("projects/org/b");
    fx.repo("projects/a/nested-inside-a");
    // A linked worktree's `.git` is a file; its main checkout is the root.
    let worktree = fx.dir("projects/a-worktree");
    fs::write(worktree.join(".git"), "gitdir: /elsewhere\n").unwrap();
    for personal in [
        "Documents/code/repo",
        "Downloads/repo",
        "Desktop/repo",
        "Pictures/repo",
        "Photos/repo",
        "Mail/repo",
        "Library/Application Support/repo",
        "models/llama",
        ".ollama/models",
        ".cache/huggingface/hub",
        "projects/node_modules/dep",
    ] {
        fx.repo(personal);
    }
    let found = discover_repositories(&fx.home, DiscoveryLimits::default());
    assert_eq!(found.repos, vec![a, b]);
    assert!(!found.truncated);
}

#[test]
fn discovery_stops_at_its_depth_and_result_limits_and_says_so() {
    let fx = FakeHome::new();
    fx.repo("one/two/three/deep");
    let shallow = fx.repo("one/shallow");
    let found = discover_repositories(&fx.home, DiscoveryLimits::default());
    assert_eq!(found.repos, vec![shallow.clone()]);

    fx.repo("one/second");
    let found = discover_repositories(
        &fx.home,
        DiscoveryLimits {
            max_results: 1,
            ..DiscoveryLimits::default()
        },
    );
    assert_eq!(found.repos.len(), 1);
    assert!(found.truncated);
}

#[cfg(unix)]
#[test]
fn home_and_anything_containing_it_is_refused_however_it_is_spelled() {
    let fx = FakeHome::new();
    let alias = fx.home.parent().unwrap().join("home-alias");
    std::os::unix::fs::symlink(&fx.home, &alias).unwrap();
    for raw in [
        "~".to_string(),
        "~/".to_string(),
        fx.home.display().to_string(),
        format!("{}/", fx.home.display()),
        format!(
            "{}/projects/..",
            fx.dir("projects").parent().unwrap().display()
        ),
        alias.display().to_string(),
        fx.home.parent().unwrap().display().to_string(),
        "/".to_string(),
    ] {
        let error = admit_folder(&raw, fx.home()).unwrap_err();
        assert!(
            error.to_string().contains("home folder") || error.to_string().contains("too broad"),
            "{raw}: {error}"
        );
    }
    let project = fx.dir("projects/a");
    assert_eq!(admit_folder("~/projects/a", fx.home()).unwrap(), project);
    assert!(admit_folder("~/missing", fx.home()).is_err());
    assert!(admit_folder("relative/path", fx.home()).is_err());
}

#[test]
fn a_trusted_home_entry_is_never_a_consented_folder() {
    let fx = FakeHome::new();
    let project = fx.dir("projects/a");
    for root in [&fx.home, &project] {
        record_workspace_trust_at(
            &fx.ledger,
            &root.to_string_lossy(),
            TrustDecision::Trust,
            NOW,
        )
        .unwrap();
    }
    assert_eq!(fx.consented(), vec![project]);
}

#[test]
fn derived_worktree_grants_are_not_listed_and_nested_roots_fold_into_their_parent() {
    let fx = FakeHome::new();
    let projects = fx.dir("projects");
    let inner = fx.dir("projects/a");
    let worktree = fx.dir("elsewhere/worktree");
    for root in [&projects, &inner] {
        record_workspace_trust_at(
            &fx.ledger,
            &root.to_string_lossy(),
            TrustDecision::Trust,
            NOW,
        )
        .unwrap();
    }
    record_derived_workspace_trust_at(
        &fx.ledger,
        &worktree.to_string_lossy(),
        DerivedTrust {
            parent_root: &inner.to_string_lossy(),
            operation: "workers.start",
        },
        NOW,
    )
    .unwrap();
    assert_eq!(fx.consented(), vec![projects]);
}

#[test]
fn no_records_the_answer_and_grants_nothing() {
    let fx = FakeHome::new();
    let project = fx.dir("projects/a");
    assert!(!consent_answered_at(&fx.ledger));
    let granted =
        record_consent_at(&fx.ledger, &[project], ConsentAnswer::No, fx.home(), NOW).unwrap();
    assert!(granted.is_empty());
    assert!(consent_answered_at(&fx.ledger));
    assert!(fx.consented().is_empty());
}

#[test]
fn yes_trusts_every_listed_folder_or_none_when_one_is_refused() {
    let fx = FakeHome::new();
    let a = fx.dir("projects/a");
    let b = fx.dir("projects/b");
    let error = record_consent_at(
        &fx.ledger,
        &[a.clone(), fx.home.clone()],
        ConsentAnswer::Yes,
        fx.home(),
        NOW,
    )
    .unwrap_err();
    assert!(error.to_string().contains("home folder"), "{error}");
    assert!(!consent_answered_at(&fx.ledger));
    assert!(fx.consented().is_empty());

    record_consent_at(
        &fx.ledger,
        &[a.clone(), b.clone()],
        ConsentAnswer::Yes,
        fx.home(),
        NOW,
    )
    .unwrap();
    assert!(consent_answered_at(&fx.ledger));
    assert_eq!(fx.consented(), vec![a, b]);
    // The ledger keeps the shape the IDE decodes.
    let saved = read_trust_ledger(&fx.ledger);
    assert_eq!(saved["folderConsent"]["answer"], "yes");
    assert_eq!(saved["entries"].as_array().unwrap().len(), 2);
}

#[test]
fn add_and_remove_edit_the_one_list() {
    let fx = FakeHome::new();
    let a = fx.dir("projects/a");
    fx.dir("projects/a/sub");
    let added = add_folder_at(&fx.ledger, "~/projects/a", fx.home(), NOW).unwrap();
    assert_eq!(
        added,
        FolderEdit {
            folder: a.clone(),
            changed: true
        }
    );
    let again = add_folder_at(&fx.ledger, "~/projects/a/sub", fx.home(), NOW).unwrap();
    assert!(
        !again.changed,
        "a folder inside a consented one is already covered"
    );
    assert!(add_folder_at(&fx.ledger, "~", fx.home(), NOW).is_err());
    assert_eq!(fx.consented(), vec![a.clone()]);

    let nested = remove_folder_at(&fx.ledger, "~/projects/a/sub", fx.home(), NOW).unwrap_err();
    assert!(
        nested.to_string().contains("remove ~/projects/a"),
        "{nested}"
    );
    let removed = remove_folder_at(&fx.ledger, "~/projects/a", fx.home(), NOW).unwrap();
    assert!(removed.changed);
    assert!(fx.consented().is_empty());
    let entry = workspace_trust_record_at(&fx.ledger, &a.to_string_lossy()).unwrap();
    assert_eq!(entry["trustLevel"], "untrusted");
    assert!(
        !remove_folder_at(&fx.ledger, "~/projects/a", fx.home(), NOW)
            .unwrap()
            .changed
    );
}

#[test]
fn containing_folder_matches_whole_path_components() {
    let fx = FakeHome::new();
    let a = fx.dir("projects/a");
    let sibling = fx.dir("projects/a-sibling");
    let roots = vec![a.clone()];
    assert_eq!(containing_folder(&a.join("src"), &roots), Some(&a));
    assert_eq!(containing_folder(&sibling, &roots), None);
}
