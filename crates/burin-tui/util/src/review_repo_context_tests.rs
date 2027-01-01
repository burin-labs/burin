use super::*;

fn changed(paths: &[&str]) -> BTreeSet<String> {
    paths.iter().map(|path| path.to_string()).collect()
}

#[test]
fn first_paragraph_skips_headings_comments_and_fences() {
    let body = "<!-- template -->\n# What changed\n\n```\nnot prose\n```\n\nThe runner now refuses an empty diff.\nIt used to report a clean review.\n\nSecond paragraph.";
    assert_eq!(
        first_paragraph(body),
        "The runner now refuses an empty diff. It used to report a clean review."
    );
}

#[test]
fn first_paragraph_of_an_empty_body_is_empty() {
    assert_eq!(first_paragraph(""), "");
    assert_eq!(first_paragraph("# Only a heading"), "");
}

#[test]
fn first_paragraph_is_capped() {
    let body = "x".repeat(MAX_SUMMARY_CHARS + 50);
    let summary = first_paragraph(&body);
    assert_eq!(summary.chars().count(), MAX_SUMMARY_CHARS + 1);
    assert!(summary.ends_with('…'));
}

#[test]
fn author_entries_drop_the_pull_request_under_review() {
    let raw = r#"[
      {"number": 10, "title": "Later", "state": "OPEN", "body": "Adds a cap."},
      {"number": 9, "title": "Earlier", "state": "MERGED", "body": "Removes the cap."}
    ]"#;
    let entries = author_entries(raw, 10, 5).expect("parsed");
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["number"], json!(9));
    assert_eq!(entries[0]["summary"], json!("Removes the cap."));
}

#[test]
fn author_entries_reject_output_that_is_not_a_list() {
    assert!(author_entries("{\"message\": \"Not Found\"}", 0, 5).is_none());
    assert!(author_entries("not json", 0, 5).is_none());
}

#[test]
fn sibling_overlap_is_by_file_not_by_directory() {
    let raw = r#"[
      {"number": 1, "title": "Neighbour", "author": {"login": "a"},
       "files": [{"path": "scripts/other.ts"}]},
      {"number": 2, "title": "Collision", "author": {"login": "b"},
       "files": [{"path": "scripts/burin-review.ts"}, {"path": "docs/x.md"}]}
    ]"#;
    let entries =
        sibling_entries(raw, 0, &changed(&["scripts/burin-review.ts"]), 10).expect("parsed");
    assert_eq!(entries[0]["overlap"], json!([]));
    assert_eq!(entries[0]["top_paths"], json!(["scripts"]));
    assert_eq!(entries[1]["overlap"], json!(["scripts/burin-review.ts"]));
    assert_eq!(entries[1]["top_paths"], json!(["docs", "scripts"]));
}

#[test]
fn sibling_entries_exclude_the_pull_request_under_review() {
    let raw = r#"[{"number": 7, "title": "Self", "files": []}]"#;
    let entries = sibling_entries(raw, 7, &changed(&[]), 10).expect("parsed");
    assert!(entries.is_empty());
}

const AFTER: &str = "100644 blob aaa    120\tscripts/lib/burin-review.ts\n\
100644 blob bbb    340\tscripts/lib/review-trigger.ts\n\
100644 blob ccc    900\tscripts/post-burin-review.ts\n\
100644 blob ddd     10\tscripts/deep/one/two/far.ts\n\
100644 blob eee    500\tdocs/unrelated.md\n";

const BEFORE: &str = "100644 blob aaa    100\tscripts/lib/burin-review.ts\n\
100644 blob zzz     50\tscripts/lib/gone.ts\n\
100644 blob ccc    900\tscripts/post-burin-review.ts\n\
100644 blob eee    500\tdocs/unrelated.md\n";

#[test]
fn repo_map_marks_added_removed_and_modified_within_two_levels() {
    let entries = repo_map_entries(
        BEFORE,
        AFTER,
        &changed(&["scripts/lib/burin-review.ts"]),
        10,
        50,
    );
    assert_eq!(entries.len(), 1);
    assert_eq!(entries[0]["directory"], json!("scripts/lib"));
    let rows = entries[0]["entries"].as_array().expect("rows");
    let by_path = |name: &str| {
        rows.iter()
            .find(|row| row["path"] == json!(name))
            .unwrap_or_else(|| panic!("{name} is in the map"))
            .clone()
    };
    assert_eq!(
        by_path("scripts/lib/burin-review.ts")["status"],
        json!("modified")
    );
    assert_eq!(
        by_path("scripts/lib/burin-review.ts")["changed"],
        json!(true)
    );
    assert_eq!(
        by_path("scripts/lib/review-trigger.ts")["status"],
        json!("added")
    );
    assert_eq!(by_path("scripts/lib/gone.ts")["status"], json!("removed"));
    // A sibling directory is not the changed file's directory.
    assert!(rows
        .iter()
        .all(|row| row["path"] != json!("docs/unrelated.md")));
    // And neither is the file one directory up.
    assert!(rows
        .iter()
        .all(|row| row["path"] != json!("scripts/post-burin-review.ts")));
}

#[test]
fn repo_map_reaches_two_levels_below_the_directory_and_no_further() {
    let entries = repo_map_entries(BEFORE, AFTER, &changed(&["scripts/x.ts"]), 10, 50);
    let rows = entries[0]["entries"].as_array().expect("rows");
    let paths: Vec<&str> = rows.iter().filter_map(|row| row["path"].as_str()).collect();
    assert!(paths.contains(&"scripts/post-burin-review.ts"), "{paths:?}");
    assert!(paths.contains(&"scripts/lib/burin-review.ts"), "{paths:?}");
    assert!(!paths.contains(&"scripts/deep/one/two/far.ts"), "{paths:?}");
}

#[test]
fn repo_map_puts_the_changed_rows_first_and_reports_what_it_cut() {
    let entries = repo_map_entries(BEFORE, AFTER, &changed(&["scripts/lib/gone.ts"]), 10, 1);
    let rows = entries[0]["entries"].as_array().expect("rows");
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0]["path"], json!("scripts/lib/gone.ts"));
    // The count is of the whole directory, so a truncated map cannot read as a
    // small directory.
    assert_eq!(entries[0]["entry_count"], json!(3));
}

#[test]
fn repo_map_without_a_base_tree_still_places_the_change() {
    let entries = repo_map_entries(
        "",
        AFTER,
        &changed(&["scripts/lib/burin-review.ts"]),
        10,
        50,
    );
    let rows = entries[0]["entries"].as_array().expect("rows");
    assert!(!rows.is_empty());
    assert!(rows.iter().all(|row| row["status"] == json!("added")));
}

#[test]
fn changed_paths_keep_a_deleted_file() {
    let diff = "diff --git a/scripts/gone.ts b/scripts/gone.ts\ndeleted file mode 100644\n--- a/scripts/gone.ts\n+++ /dev/null\n@@ -1 +0,0 @@\n-x\n";
    assert_eq!(changed_paths_from_diff(diff), vec!["scripts/gone.ts"]);
}

#[test]
fn changed_paths_cover_a_rename_on_both_sides() {
    let diff = "diff --git a/old/name.rs b/new/name.rs\n--- a/old/name.rs\n+++ b/new/name.rs\n";
    assert_eq!(
        changed_paths_from_diff(diff),
        vec!["new/name.rs".to_string(), "old/name.rs".to_string()]
    );
}

#[test]
fn changed_paths_preserve_spaces_in_git_diff_markers() {
    let diff = concat!(
        "diff --git a/src/old name.rs b/src/new name.rs\n",
        "--- a/src/old name.rs\t\n",
        "+++ b/src/new name.rs\t\n",
    );
    assert_eq!(
        changed_paths_from_diff(diff),
        vec!["src/new name.rs".to_string(), "src/old name.rs".to_string()]
    );
}

#[test]
fn binary_diff_header_preserves_a_same_path_with_spaces() {
    let diff = "diff --git a/assets/icon set.bin b/assets/icon set.bin\nBinary files a/assets/icon set.bin and b/assets/icon set.bin differ\n";
    assert_eq!(
        changed_paths_from_diff(diff),
        vec!["assets/icon set.bin".to_string()]
    );
}

#[test]
fn git_quoted_paths_decode_octal_bytes_without_json_assumptions() {
    let diff = concat!(
        "diff --git \"a/docs/space\\040name.txt\" \"b/docs/space\\040name.txt\"\n",
        "--- \"a/docs/space\\040name.txt\"\n",
        "+++ \"b/docs/space\\040name.txt\"\n",
    );
    assert_eq!(
        changed_paths_from_diff(diff),
        vec!["docs/space name.txt".to_string()]
    );
}

#[test]
fn rename_only_diff_uses_its_explicit_paths() {
    let diff = concat!(
        "diff --git a/old name.rs b/new name.rs\n",
        "similarity index 100%\n",
        "rename from old name.rs\n",
        "rename to new name.rs\n",
    );
    assert_eq!(
        changed_paths_from_diff(diff),
        vec!["new name.rs".to_string(), "old name.rs".to_string()]
    );
}

#[test]
fn an_existing_exact_pr_head_is_used_without_moving_the_checkout() {
    // The helper below and the production lookup both shell out, so the
    // isolation has to cover the process rather than one command.
    let _git = crate::test_env::isolated_git();
    let repo = tempfile::tempdir().expect("repo");
    let git = |args: &[&str]| {
        let output = std::process::Command::new("git")
            .args(args)
            .current_dir(repo.path())
            .output()
            .expect("run git");
        assert!(
            output.status.success(),
            "git {args:?}: {}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8_lossy(&output.stdout).trim().to_string()
    };
    git(&["init", "-q"]);
    git(&["config", "user.email", "review-context@test"]);
    git(&["config", "user.name", "Review Context"]);
    std::fs::write(repo.path().join("body.rs"), "before\n").expect("before");
    git(&["add", "body.rs"]);
    git(&["commit", "-qm", "before"]);
    let before = git(&["rev-parse", "HEAD"]);
    std::fs::write(repo.path().join("body.rs"), "at pull request head\n").expect("after");
    git(&["commit", "-qam", "pull request head"]);
    let pull_head = git(&["rev-parse", "HEAD"]);
    git(&["checkout", "-q", &before]);

    let context = gather(
        &ReviewRepoContextOptions {
            repository: "example-org/example-repo".to_string(),
            pr_number: 8469,
            base_rev: before.clone(),
            head_rev: pull_head,
            project_root: repo.path().to_string_lossy().to_string(),
            ..ReviewRepoContextOptions::default()
        },
        "diff --git a/body.rs b/body.rs\n--- a/body.rs\n+++ b/body.rs\n",
        "diff --git a/body.rs b/body.rs\n--- a/body.rs\n+++ b/body.rs\n",
    );

    assert_eq!(
        git(&["rev-parse", "HEAD"]),
        before,
        "checkout must not move"
    );
    assert_eq!(
        context["changed_file_contents"]["entries"][0]["content"],
        json!("at pull request head\n")
    );
}

#[test]
fn census_reports_an_unavailable_section_with_its_reason() {
    let context = json!({
        "author_trajectory": unavailable("no token"),
        "sibling_pull_requests": available(vec![json!({"number": 1})]),
        "repo_map": available(vec![]),
    });
    let census = census(&context);
    assert_eq!(census["author_trajectory"]["available"], json!(false));
    assert_eq!(census["author_trajectory"]["reason"], json!("no token"));
    assert_eq!(census["sibling_pull_requests"]["count"], json!(1));
    // An available-but-empty section is not the same as an absent one, and the
    // census has to keep them apart or the receipt cannot either.
    assert_eq!(census["repo_map"]["available"], json!(true));
    assert_eq!(census["repo_map"]["count"], json!(0));
}

#[test]
fn gather_without_a_repository_reports_why_rather_than_an_empty_list() {
    let value = gather(&ReviewRepoContextOptions::default(), "", "");
    assert!(
        value.get("schema").is_none(),
        "the document carries no version; the consumer validates its shape"
    );
    for section in [
        "change_intent",
        "author_trajectory",
        "sibling_pull_requests",
        "repo_map",
        "changed_file_contents",
        "referenced_definitions",
    ] {
        assert_eq!(value[section]["available"], json!(false), "{section}");
        assert!(
            !value[section]["reason"]
                .as_str()
                .unwrap_or_default()
                .is_empty(),
            "{section} must say why"
        );
    }
}

#[test]
fn harn_consumer_projects_every_section_and_pins_no_version() {
    // This test used to assert that both surfaces declared the SAME version
    // string. That coupling has since been removed: a review can run
    // the merge base's binary against the head's pipelines, so two copies of
    // one version sit on different commits by design and a bump on either
    // side alone discarded the whole document.
    //
    // The section-by-section projection check is the part worth keeping, and
    // it is now the only check: the consumer decides by SHAPE. So this asserts
    // both halves of that, including the negative one, because a parity test
    // deleted without a replacement leaves nothing watching the seam.
    let consumer = include_str!(
        "../../../../Sources/BurinCore/Resources/pipelines/lib/runtime/review-input-context.harn"
    );
    assert!(
        !consumer.contains("REVIEW_REPO_CONTEXT_SCHEMA"),
        "the consumer must not reintroduce a version constant for a document that carries none"
    );
    let produced = gather(&ReviewRepoContextOptions::default(), "", "");
    let produced = produced.as_object().expect("typed producer document");
    assert!(
        !produced.contains_key("schema"),
        "the producer must not reintroduce a version the consumer does not read"
    );
    for section in produced.keys() {
        assert!(
            consumer.contains(&format!("{section}: ReviewContextSection")),
            "the Harn consumer must project producer section {section}"
        );
        assert!(
            consumer.contains(&format!("\"{section}\"")),
            "the Harn consumer must name producer section {section} among the ones it knows, \
             or a document carrying only that section reads as unrecognized"
        );
    }
}

#[test]
fn review_pr_reference_needs_a_whole_identity() {
    assert_eq!(
        parse_review_pr("example-org/example-repo#8371"),
        Some(("example-org/example-repo".to_string(), 8371))
    );
    assert_eq!(parse_review_pr("8371"), None);
    assert_eq!(parse_review_pr("example-repo#8371"), None);
    assert_eq!(parse_review_pr("example-org/example-repo#0"), None);
    assert_eq!(parse_review_pr("example-org/example-repo#x"), None);
}

/// A file the head does not have is NAMED, not dropped.
///
/// The bundle exists so the model can stop asking for changed files one at a
/// time. That only holds if a file missing from it is distinguishable from a
/// file the bundle simply did not mention: the first means "deleted here", the
/// second would mean "go and look", and silently omitting teaches the wrong one.
#[test]
fn a_changed_file_absent_from_the_head_says_so_instead_of_vanishing() {
    let repo = tempfile::tempdir().expect("tempdir");
    let root = repo.path().to_string_lossy().to_string();
    let options = ReviewRepoContextOptions {
        head_rev: "HEAD".to_string(),
        project_root: root,
        ..ReviewRepoContextOptions::default()
    };
    // No git repository here at all, so every `git show` fails. Every changed
    // path must still appear, each carrying a reason.
    let diff = concat!(
        "diff --git a/src/gone.rs b/src/gone.rs\n",
        "diff --git a/src/also.rs b/src/also.rs\n",
    );
    let value = gather(&options, diff, diff);
    let entries = value["changed_file_contents"]["entries"]
        .as_array()
        .expect("entries");
    assert_eq!(entries.len(), 2, "every changed path is accounted for");
    for entry in entries {
        assert_eq!(entry["carried"], json!(false));
        assert!(
            !entry["reason"].as_str().unwrap_or_default().is_empty(),
            "an uncarried file must say why"
        );
        assert_eq!(entry["content"], json!(""));
    }
}

/// A local diff describes the working tree, not `HEAD`.
///
/// The falsifier is a body that exists only on disk: reading `HEAD:path`
/// either fails or returns the pre-change source, while the canonical
/// before-push review must carry the edited body the diff actually describes.
#[test]
fn a_local_diff_carries_the_edited_working_tree_body() {
    let repo = tempfile::tempdir().expect("tempdir");
    let source = repo.path().join("src");
    std::fs::create_dir_all(&source).expect("source directory");
    std::fs::write(source.join("edited.rs"), "pub fn after_change() {}\n").expect("edited body");
    let options = ReviewRepoContextOptions {
        head_rev: "HEAD".to_string(),
        changed_files_from_worktree: true,
        project_root: repo.path().to_string_lossy().to_string(),
        ..ReviewRepoContextOptions::default()
    };
    let diff = "diff --git a/src/edited.rs b/src/edited.rs\n";

    let value = gather(&options, diff, diff);

    let entry = &value["changed_file_contents"]["entries"][0];
    assert_eq!(entry["carried"], json!(true));
    assert_eq!(entry["content"], json!("pub fn after_change() {}\n"));
}

#[test]
fn workflow_source_is_complete_without_widening_ordinary_file_limits() {
    let repo = tempfile::tempdir().expect("tempdir");
    std::fs::create_dir_all(repo.path().join(".github/workflows")).unwrap();
    let body = format!(
        "# {}\njobs:\n  checks:\n    steps:\n      - run: echo owner-at-tail\n",
        "padding".repeat(MAX_ONE_CHANGED_FILE_BYTES / 7 + 1)
    );
    std::fs::write(repo.path().join(".github/workflows/ci.yml"), &body).unwrap();
    std::fs::write(repo.path().join("ordinary.txt"), &body).unwrap();
    let options = ReviewRepoContextOptions {
        changed_files_from_worktree: true,
        project_root: repo.path().to_string_lossy().to_string(),
        ..ReviewRepoContextOptions::default()
    };
    let value = gather(&options, "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\ndiff --git a/ordinary.txt b/ordinary.txt\n", "diff --git a/.github/workflows/ci.yml b/.github/workflows/ci.yml\ndiff --git a/ordinary.txt b/ordinary.txt\n");
    let entries = value["changed_file_contents"]["entries"]
        .as_array()
        .unwrap();
    let workflow = entries
        .iter()
        .find(|entry| entry["path"] == ".github/workflows/ci.yml")
        .unwrap();
    assert_eq!(
        workflow["truncated"], false,
        "the parser needs the complete workflow"
    );
    assert_eq!(workflow["content"], body);
    let ordinary = entries
        .iter()
        .find(|entry| entry["path"] == "ordinary.txt")
        .unwrap();
    assert_eq!(ordinary["truncated"], true);
    assert!(ordinary["content"].as_str().unwrap().len() <= MAX_ONE_CHANGED_FILE_BYTES);
}

#[test]
fn workflow_source_still_obeys_the_aggregate_context_budget() {
    let repo = tempfile::tempdir().expect("tempdir");
    std::fs::create_dir_all(repo.path().join(".github/workflows")).unwrap();
    let body = "x".repeat(MAX_CHANGED_FILE_BYTES * 2 / 3);
    for name in ["a.yml", "b.yaml"] {
        std::fs::write(repo.path().join(".github/workflows").join(name), &body).unwrap();
    }
    let options = ReviewRepoContextOptions {
        changed_files_from_worktree: true,
        project_root: repo.path().to_string_lossy().to_string(),
        ..ReviewRepoContextOptions::default()
    };
    let value = gather(&options, "diff --git a/.github/workflows/a.yml b/.github/workflows/a.yml\ndiff --git a/.github/workflows/b.yaml b/.github/workflows/b.yaml\n", "diff --git a/.github/workflows/a.yml b/.github/workflows/a.yml\ndiff --git a/.github/workflows/b.yaml b/.github/workflows/b.yaml\n");
    let entries = value["changed_file_contents"]["entries"]
        .as_array()
        .unwrap();
    let served: usize = entries
        .iter()
        .map(|entry| entry["content"].as_str().unwrap().len())
        .sum();
    assert!(served <= MAX_CHANGED_FILE_BYTES);
    assert_eq!(entries[0]["truncated"], false);
    assert_eq!(
        entries[1]["truncated"], true,
        "the remaining shared budget still limits a workflow"
    );
}

/// A relative path can still escape through a symlinked parent directory.
///
/// `--from-diff` accepts a caller-supplied diff, so lexical `..` checks alone
/// do not prove that the file being carried belongs to the reviewed checkout.
#[cfg(unix)]
#[test]
fn a_local_diff_does_not_follow_a_parent_symlink_outside_the_repository() {
    use std::os::unix::fs::symlink;

    let repo = tempfile::tempdir().expect("repo tempdir");
    let outside = tempfile::tempdir().expect("outside tempdir");
    std::fs::write(outside.path().join("secret.rs"), "must not be carried\n").expect("secret");
    symlink(outside.path(), repo.path().join("linked")).expect("parent symlink");
    let options = ReviewRepoContextOptions {
        head_rev: "HEAD".to_string(),
        changed_files_from_worktree: true,
        project_root: repo.path().to_string_lossy().to_string(),
        ..ReviewRepoContextOptions::default()
    };
    let diff = "diff --git a/linked/secret.rs b/linked/secret.rs\n";

    let value = gather(&options, diff, diff);

    let entry = &value["changed_file_contents"]["entries"][0];
    assert_eq!(entry["carried"], json!(false));
    assert!(entry["reason"]
        .as_str()
        .unwrap_or_default()
        .contains("outside the repository"));
    assert_eq!(entry["content"], json!(""));
}

/// Truncation never splits a character and never exceeds the cap.
#[test]
fn a_carried_file_is_cut_on_a_character_boundary() {
    let text = "\u{00e9}".repeat(100);
    for cap in [0usize, 1, 3, 7, 199, 200] {
        let (cut, _) = truncate_bytes(&text, cap);
        assert!(cut.len() <= cap, "cap {cap} respected");
        assert!(text.starts_with(&cut), "cap {cap} keeps a prefix");
    }
}

/// The census reports every section the gather produces.
///
/// The guard, not a restatement: a section added to `gather` and forgotten in
/// the census is carried into the review and reported nowhere, so the artifact
/// that answers "what was this review shown" quietly stops answering it.
#[test]
fn the_census_covers_every_gathered_section() {
    let value = gather(&ReviewRepoContextOptions::default(), "", "");
    let census = census(&value);
    let gathered: Vec<String> = value
        .as_object()
        .expect("object")
        .keys()
        .filter(|key| key.as_str() != "schema")
        .cloned()
        .collect();
    let reported: Vec<String> = census
        .as_object()
        .expect("object")
        .keys()
        .cloned()
        .collect();
    assert_eq!(
        gathered, reported,
        "every gathered section must be censused"
    );
}

/// Only names the change actually mentions are looked up, and only once each.
///
/// The falsifier for "one deterministic pass": a removed line's identifier and
/// a name the changed files define themselves must not appear, or the bundle
/// spends its budget answering questions the change never asked.
#[test]
fn referenced_symbols_come_from_added_lines_outside_the_changed_files() {
    let mut changed = BTreeSet::new();
    changed.insert("crates/thing/src/collector.rs".to_string());
    let diff = concat!(
        "diff --git a/crates/thing/src/collector.rs b/crates/thing/src/collector.rs\n",
        "+++ b/crates/thing/src/collector.rs\n",
        "+    let outcome = reconcile_budget(collector, limit);\n",
        "+    reconcile_budget(outcome, limit);\n",
        "-    let stale = abandoned_helper(limit);\n",
        "     let untouched = context_line_symbol();\n",
    );
    let symbols = referenced_symbols(diff, &changed);
    assert!(
        symbols.contains(&"reconcile_budget".to_string()),
        "an added call is looked up"
    );
    assert!(
        !symbols.contains(&"abandoned_helper".to_string()),
        "a removed line is not"
    );
    assert!(
        !symbols.contains(&"context_line_symbol".to_string()),
        "a context line is not"
    );
    assert!(
        !symbols.contains(&"collector".to_string()),
        "a changed file defines its own name"
    );
    assert!(
        !symbols.contains(&"limit".to_string()),
        "a short name is not worth a grep"
    );
    assert_eq!(
        symbols
            .iter()
            .filter(|name| name.as_str() == "reconcile_budget")
            .count(),
        1,
        "a name repeated in the diff is looked up once"
    );
}

/// A definition inside a file the bundle already carries is not carried twice.
#[test]
fn definition_sites_skip_the_files_the_bundle_already_holds() {
    let mut changed = BTreeSet::new();
    changed.insert("src/carried.rs".to_string());
    let raw = concat!(
        "HEAD:src/carried.rs:12:pub fn reconcile_budget() {\n",
        "HEAD:src/elsewhere.rs:40:pub fn reconcile_budget() {\n",
    );
    let sites = definition_sites(raw, |path| changed.contains(path), 3);
    assert_eq!(sites.len(), 1, "only the site outside the carried files");
    assert_eq!(sites[0]["path"], json!("src/elsewhere.rs"));
    assert_eq!(sites[0]["number"], json!(40));
}

/// An unreadable repository cannot prove that a declaration is absent.
#[test]
fn an_unreadable_definition_search_is_not_reported_as_a_missing_dependency() {
    let repo = tempfile::tempdir().expect("tempdir");
    let options = ReviewRepoContextOptions {
        head_rev: "HEAD".to_string(),
        project_root: repo.path().to_string_lossy().to_string(),
        ..ReviewRepoContextOptions::default()
    };
    let diff = concat!(
        "diff --git a/src/one.rs b/src/one.rs\n",
        "+++ b/src/one.rs\n",
        "+    reconcile_budget();\n",
    );
    let value = gather(&options, diff, diff);
    assert_eq!(value["referenced_definitions"]["available"], json!(false));
    assert!(!value["referenced_definitions"]["reason"]
        .as_str()
        .unwrap()
        .is_empty());
}

#[test]
fn declaration_search_preserves_each_symbol_and_distinguishes_a_measured_absence() {
    let _git = crate::test_env::isolated_git();
    let repo = tempfile::tempdir().expect("repo");
    let git = |args: &[&str]| {
        let output = std::process::Command::new("git")
            .args(args)
            .env("GIT_AUTHOR_NAME", "Review fixture")
            .env("GIT_AUTHOR_EMAIL", "review@example.invalid")
            .env("GIT_COMMITTER_NAME", "Review fixture")
            .env("GIT_COMMITTER_EMAIL", "review@example.invalid")
            .current_dir(repo.path())
            .output()
            .expect("git");
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
    };
    git(&["init", "-q"]);
    std::fs::write(
        repo.path().join("definitions.rs"),
        concat!(
            "pub fn reconcile_budget_extra() {}\n",
            "pub fn reconcile_budget() {} pub struct OtherBudget {}\n",
            "pub fn reconcile_budget() {}\n",
            "pub fn reconcile_budget() {}\n",
            "pub fn reconcile_budget() {}\n",
        ),
    )
    .unwrap();
    std::fs::write(
        repo.path().join("carried.rs"),
        "pub fn reconcile_budget() {}\n",
    )
    .unwrap();
    git(&["add", "."]);
    git(&["commit", "-qm", "declarations"]);
    #[cfg(unix)]
    let _query_counter = {
        use std::os::unix::fs::PermissionsExt;
        let guard = crate::test_env::EnvGuard::new(&[GIT_BINARY_ENV]);
        let wrapper = repo.path().join("git-query-counter");
        std::fs::write(
            &wrapper,
            "#!/bin/sh\nprintf . >> \"$0.calls\"\nexec git \"$@\"\n",
        )
        .unwrap();
        std::fs::set_permissions(&wrapper, std::fs::Permissions::from_mode(0o755)).unwrap();
        guard.set(GIT_BINARY_ENV, wrapper.to_str().unwrap());
        guard
    };
    let options = ReviewRepoContextOptions {
        head_rev: "HEAD".to_string(),
        project_root: repo.path().to_string_lossy().into_owned(),
        ..ReviewRepoContextOptions::default()
    };
    let section = gather_referenced_definitions(
        &options,
        &changed(&["carried.rs"]),
        "+ reconcile_budget(OtherBudget, absent_dependency);\n",
    );
    assert!(section.available);
    assert_eq!(section.entries.len(), 3);
    assert_eq!(section.entries[0]["symbol"], json!("reconcile_budget"));
    assert_eq!(section.entries[0]["sites"].as_array().unwrap().len(), 3);
    assert_eq!(section.entries[0]["sites"][0]["number"], json!(2));
    assert_eq!(
        section.entries[0]["sites"][0]["path"],
        json!("definitions.rs")
    );
    assert_eq!(section.entries[1]["symbol"], json!("OtherBudget"));
    assert_eq!(section.entries[1]["sites"][0]["number"], json!(2));
    assert_eq!(section.entries[2]["symbol"], json!("absent_dependency"));
    assert_eq!(section.entries[2]["carried"], json!(false));
    #[cfg(unix)]
    assert_eq!(
        std::fs::read(repo.path().join("git-query-counter.calls")).unwrap(),
        b".",
        "all symbols must share one actual repository query"
    );
    let empty =
        gather_referenced_definitions(&options, &BTreeSet::new(), "+ absent_dependency();\n");
    assert!(empty.available);
    assert_eq!(empty.entries[0]["carried"], json!(false));
}

/// The corpus the differential test runs. Each entry is a diff shape the old
/// parser was written against, so an equivalence that holds here is an
/// equivalence on everything the parser was ever asked to handle.
fn diff_corpus() -> Vec<(&'static str, String)> {
    vec![
        ("ordinary edit", "diff --git a/src/app.ts b/src/app.ts\nindex 1..2 100644\n--- a/src/app.ts\n+++ b/src/app.ts\n@@ -1 +1 @@\n-old\n+new\n".to_string()),
        ("deletion", "diff --git a/gone.rs b/gone.rs\ndeleted file mode 100644\n--- a/gone.rs\n+++ /dev/null\n@@ -1 +0,0 @@\n-was here\n".to_string()),
        ("addition", "diff --git a/new.rs b/new.rs\nnew file mode 100644\n--- /dev/null\n+++ b/new.rs\n@@ -0,0 +1 @@\n+fresh\n".to_string()),
        ("rename", "diff --git a/old/name.rs b/new/name.rs\nsimilarity index 98%\nrename from old/name.rs\nrename to new/name.rs\n".to_string()),
        ("path with a space", "diff --git a/dir/a b.txt b/dir/a b.txt\n--- a/dir/a b.txt\n+++ b/dir/a b.txt\n@@ -1 +1 @@\n-x\n+y\n".to_string()),
        ("two files", "diff --git a/one.rs b/one.rs\n--- a/one.rs\n+++ b/one.rs\n@@ -1 +1 @@\n-a\n+b\ndiff --git a/two.rs b/two.rs\n--- a/two.rs\n+++ b/two.rs\n@@ -1 +1 @@\n-c\n+d\n".to_string()),
        ("binary, header only", "diff --git a/logo.png b/logo.png\nindex 1..2 100644\nBinary files a/logo.png and b/logo.png differ\n".to_string()),
        ("empty", String::new()),
        ("prose that mentions a header", "diff --git a/notes.md b/notes.md\n--- a/notes.md\n+++ b/notes.md\n@@ -1 +1 @@\n-x\n+the line diff --git a/fake b/fake is quoted here\n".to_string()),
    ]
}

#[test]
fn the_single_walk_names_the_same_paths_as_the_parser_it_replaced() {
    for (label, diff) in diff_corpus() {
        assert_eq!(
            changed_paths_from_diff(&diff),
            changed_paths_from_diff_legacy(&diff),
            "the new walk changed which paths are named for: {label}"
        );
    }
}

#[test]
fn the_corpus_would_catch_a_broken_walk() {
    // A differential test between two functions passes vacuously if the corpus
    // names nothing. This is its negative control.
    let named: usize = diff_corpus()
        .iter()
        .map(|(_, diff)| changed_paths_from_diff(diff).len())
        .sum();
    assert!(named >= 9, "the corpus only names {named} paths");
}

#[test]
fn every_file_is_measured_and_classified_from_the_whole_diff() {
    let data = "x".repeat(4096);
    let diff = format!(
        "diff --git a/data/ledger.ndjson b/data/ledger.ndjson\n--- a/data/ledger.ndjson\n+++ b/data/ledger.ndjson\n@@ -1 +1 @@\n-{data}\n+{data}\ndiff --git a/scripts/lib/window.harn b/scripts/lib/window.harn\n--- a/scripts/lib/window.harn\n+++ b/scripts/lib/window.harn\n@@ -1 +1 @@\n-old\n+new\n"
    );
    let files = changed_files_from_diff(&diff);
    assert_eq!(files.len(), 2, "{files:?}");

    assert_eq!(files[0].path, "data/ledger.ndjson");
    assert_eq!(files[0].kind, ChangedFileKind::Artifact);
    assert_eq!(files[1].path, "scripts/lib/window.harn");
    assert_eq!(files[1].kind, ChangedFileKind::Source);

    // The point of the change: the small code file is named even though the
    // data file ahead of it is larger than the prompt's diff budget, and the
    // two are measured apart rather than as one total.
    assert!(files[0].diff_bytes > 8_000, "{:?}", files[0]);
    assert!(files[1].diff_bytes < 200, "{:?}", files[1]);
    assert_eq!(
        files.iter().map(|file| file.diff_bytes).sum::<usize>(),
        diff.len(),
        "every byte of the diff belongs to exactly one file's section"
    );
}

#[test]
fn a_truncated_diff_loses_files_that_the_whole_diff_keeps() {
    // The defect, stated as a test. This is what the reviewer saw: the code
    // files sat past the byte cut, so the changed set never contained them and
    // the receipt reported the survivors as the whole change.
    let data = "y".repeat(80_000);
    let diff = format!(
        "diff --git a/data/ledger.ndjson b/data/ledger.ndjson\n--- a/data/ledger.ndjson\n+++ b/data/ledger.ndjson\n@@ -1 +1 @@\n+{data}\ndiff --git a/scripts/lib/window.harn b/scripts/lib/window.harn\n--- a/scripts/lib/window.harn\n+++ b/scripts/lib/window.harn\n@@ -1 +1 @@\n+new\n"
    );
    let truncated = &diff[..60_000];

    let whole = changed_paths_from_diff(&diff);
    let cut = changed_paths_from_diff(truncated);
    assert!(whole.contains(&"scripts/lib/window.harn".to_string()));
    assert!(
        !cut.contains(&"scripts/lib/window.harn".to_string()),
        "the fixture must actually reproduce the cut, or this proves nothing"
    );
    assert_eq!(whole.len(), 2);
    assert_eq!(cut.len(), 1);
}

/// bc#9687: the review is shown what prompted the change, so it can judge the
/// approach. The pull request carries its body without template comments, and
/// each issue it closes follows with its own text.
#[test]
fn change_intent_carries_the_body_and_the_closed_issues() {
    let raw = r#"{"data": {"repository": {"pullRequest": {"number": 9632,
        "title": "Credit a background verifier",
        "body": "<!-- template -->\nThe host saw the verifier pass.\n<!-- footer -->",
        "closingIssuesReferences": {"nodes": [
            {"number": 9630, "title": "Credit it", "body": "Steps."}
        ]}}}}}"#;
    let entries = change_intent_entries(raw).expect("parses");
    assert_eq!(entries.len(), 2);
    assert_eq!(entries[0]["kind"], json!("pull_request"));
    assert_eq!(entries[0]["number"], json!(9632));
    assert_eq!(entries[0]["body"], json!("The host saw the verifier pass."));
    assert_eq!(entries[1]["kind"], json!("issue"));
    assert_eq!(entries[1]["title"], json!("Credit it"));
    assert!(change_intent_entries("not json").is_none());
    assert!(
        change_intent_entries(r#"{"data": {"repository": {"pullRequest": null}}}"#).is_none(),
        "a missing pull request is unparseable, not an empty intent"
    );
    let long = format!(
        r#"{{"data": {{"repository": {{"pullRequest": {{"number": 1, "title": "t", "body": "{}"}}}}}}}}"#,
        "a".repeat(5_000)
    );
    let entries = change_intent_entries(&long).expect("parses");
    assert_eq!(
        entries[0]["body"]
            .as_str()
            .unwrap_or_default()
            .chars()
            .count(),
        5_000,
        "the host carries the complete body; Harn owns the prompt budget"
    );
}

#[test]
fn change_intent_keeps_partial_references_and_names_acquisition_gaps() {
    let raw = json!({"data": {"repository": {"pullRequest": {
        "number": 10217, "title": "Partial work", "body": "Refs #10206 items: 1, 2",
        "bodyHTML": concat!(
            "<a data-url=\"https://github.com/example-org/example-repo/issues/10206\">#10206</a>",
            "<a data-url=\"https://github.com/example-org/example-repo/issues/10206\">duplicate</a>",
            "<a data-url=\"https://github.com/burin-labs/harn/issues/10206\">cross repo</a>",
            "<a data-url=\"https://github.com/example-org/example-repo/issues/9314\">extra</a>",
            "<a data-url=\"https://github.com/example-org/example-repo/pull/99\">PR</a>",
            "<code>&lt;a data-url=&quot;https://github.com/burin-labs/harn/issues/7&quot;&gt;</code>"
        ),
        "closingIssuesReferences": {"totalCount": 0, "nodes": []}
    }}}}).to_string();
    let entries = change_intent_entries(&raw).expect("intent");
    assert_eq!(
        entries.len(),
        4,
        "deduplicate identity, not cross-repository numbers"
    );
    assert_eq!(entries[0]["reference_scan_available"], true);
    assert_eq!(entries[1]["number"], 10206);
    assert_eq!(entries[1]["repository"], "example-org/example-repo");
    assert_eq!(entries[2]["repository"], "burin-labs/harn");
    assert_eq!(entries[3]["available"], false);
    assert!(entries[3]["reason"].as_str().unwrap().contains("budget"));
    assert!(entries[3]["url"]
        .as_str()
        .unwrap()
        .ends_with("/issues/9314"));
}

#[test]
fn change_intent_preserves_acceptance_after_the_old_cutoff() {
    let body = format!("{}\nNo public product is needed.", "x".repeat(2_084));
    let raw = json!({"data": {"repository": {"pullRequest": {
        "number": 10217, "body": "Refs #10206", "bodyHTML": "",
        "closingIssuesReferences": {"totalCount": 1, "nodes": [
            {"number": 10206, "title": "Portable artifacts", "body": body,
             "url": "https://github.com/example-org/example-repo/issues/10206"}
        ]}
    }}}})
    .to_string();
    let entries = change_intent_entries(&raw).expect("intent");
    assert!(entries[1]["body"]
        .as_str()
        .unwrap()
        .contains("No public product is needed."));
    assert_eq!(entries[1]["available"], true);
}

#[test]
fn within_requires_a_path_segment_boundary() {
    assert!(within("src/a.rs", "src", 2));
    assert!(!within("srcfoo/a.rs", "src", 2));
    assert!(!within("src", "src", 2));
    assert!(within("a.rs", "", 2));
}
