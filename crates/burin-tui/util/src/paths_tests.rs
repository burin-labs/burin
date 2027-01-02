//! Tests for [`super`], path resolution and pipelines-root provenance.

use super::*;
use crate::test_env::EnvGuard;

#[test]
fn default_harn_state_repairs_the_generated_metadata_only_gitignore() {
    let project = tempfile::TempDir::new().unwrap();
    let state = project.path().join(".harn");
    std::fs::create_dir(&state).unwrap();
    std::fs::write(state.join(".gitignore"), LEGACY_METADATA_GITIGNORE).unwrap();
    prepare_harn_state_dir_with_override(project.path(), None);
    assert_eq!(
        std::fs::read_to_string(state.join(".gitignore")).unwrap(),
        default_harn_state_gitignore()
    );
    std::fs::write(state.join(".gitignore"), "# My project policy\nmetadata/\n").unwrap();
    prepare_harn_state_dir_with_override(project.path(), None);
    assert_eq!(
        std::fs::read_to_string(state.join(".gitignore")).unwrap(),
        "# My project policy\nmetadata/\n"
    );
}

#[test]
fn installed_ide_helper_discovers_its_code_and_pipeline_resources() {
    for bundle_layout in ["", "Contents/Resources"] {
        assert_installed_ide_resources(bundle_layout);
    }
}

fn assert_installed_ide_resources(bundle_layout: &str) {
    let root = tempfile::TempDir::new().unwrap();
    let contents = root.path().join("Burin Code.app/Contents");
    let helper = contents.join("Helpers");
    std::fs::create_dir_all(&helper).unwrap();
    let binary = contents.join("Resources/bin/harn");
    std::fs::create_dir_all(binary.parent().unwrap()).unwrap();
    std::fs::write(&binary, "installed runtime").unwrap();
    let core_resources = contents
        .join("Resources/burin_BurinCore.bundle")
        .join(bundle_layout);
    let pipelines = make_pipelines_root(&core_resources.join("pipelines"));
    let catalog = core_resources.join("provider-catalog/provider-catalog.json");
    std::fs::create_dir_all(catalog.parent().unwrap()).unwrap();
    std::fs::write(&catalog, "{}").unwrap();
    let providers = core_resources.join("providers.toml");
    std::fs::write(&providers, "# bundled providers").unwrap();
    for executable_dir in [&helper, &contents.join("MacOS")] {
        assert_eq!(
            installed_resource_candidates(executable_dir, "providers.toml", "providers.toml")
                .into_iter()
                .find(|path| path.is_file()),
            Some(providers.clone()),
        );
        assert_eq!(
            installed_resource_candidates(
                executable_dir,
                "provider-catalog/provider-catalog.json",
                "provider-catalog/provider-catalog.json",
            )
            .into_iter()
            .find(|path| path.is_file()),
            Some(catalog.clone()),
        );
    }
    assert_eq!(
        installed_resource_candidates(&helper, "harn", "harn")
            .into_iter()
            .find(|path| path.is_file()),
        Some(binary.clone()),
    );
    std::fs::remove_file(binary).unwrap();
    assert!(installed_resource_candidates(&helper, "harn", "harn")
        .into_iter()
        .all(|path| !path.is_file()));
    let bundled_binary = core_resources.join("harn");
    std::fs::write(&bundled_binary, "bundled runtime").unwrap();
    assert_eq!(
        installed_resource_candidates(&helper, "harn", "harn")
            .into_iter()
            .find(|path| path.is_file()),
        Some(bundled_binary),
    );
    let decoy = root.path().join("unrelated/Contents/Helpers");
    std::fs::create_dir_all(&decoy).unwrap();
    let decoy_resources = root
        .path()
        .join("unrelated/Contents/Resources/burin_BurinCore.bundle")
        .join(bundle_layout);
    make_pipelines_root(&decoy_resources.join("pipelines"));
    std::fs::write(decoy_resources.join("harn"), "unrelated runtime").unwrap();
    assert_eq!(search_pipelines_root(Some(&decoy), None, None, None), None);
    assert!(installed_resource_candidates(&decoy, "harn", "harn")
        .into_iter()
        .all(|path| !path.is_file()));
    assert_eq!(
        search_pipelines_root(Some(&helper), None, None, None),
        Some((pipelines.clone(), PipelineRootSource::BesideExecutable)),
    );
    assert_eq!(
        search_pipelines_root(Some(&contents.join("MacOS")), None, None, None),
        Some((pipelines.clone(), PipelineRootSource::BesideExecutable)),
    );
    std::fs::remove_file(pipelines.join(PIPELINE_REL)).unwrap();
    assert_eq!(search_pipelines_root(Some(&helper), None, None, None), None);
    assert_eq!(
        installed_resource_candidates(
            &root.path().join("unrelated/Contents/Helpers"),
            "harn",
            "harn"
        )
        .len(),
        2,
        "a Contents name outside an app is not a bundle layout",
    );
    std::fs::remove_file(catalog).unwrap();
    std::fs::remove_file(providers).unwrap();
    for (bin_rel, share_rel) in [
        ("providers.toml", "providers.toml"),
        (
            "provider-catalog/provider-catalog.json",
            "provider-catalog/provider-catalog.json",
        ),
    ] {
        assert!(installed_resource_candidates(&helper, bin_rel, share_rel)
            .into_iter()
            .all(|path| !path.is_file()));
    }
}

/// Create a pipelines root at `dir` by writing the file that defines one.
fn make_pipelines_root(dir: &Path) -> PathBuf {
    let root = dir.to_path_buf();
    std::fs::create_dir_all(root.join("mode")).unwrap();
    std::fs::write(root.join(PIPELINE_REL), "// test\n").unwrap();
    normalize(root)
}

fn make_repo_pipelines(repo: &Path) -> PathBuf {
    crate::workspace_trust::declare_trusted_for_run(&repo.to_string_lossy());
    make_pipelines_root(&repo.join(REPO_PIPELINES_REL))
}

/// Write the artifacts Harn's frozen install actually requires: the pointer
/// naming the active generation, and that generation's `generation.toml`,
/// `harn.lock`, `lease.lock` and `packages`. A bare directory under
/// `package-generations` is not an install, and a fixture that wrote one is
/// how an incomplete package state became the acceptance condition
/// (bc#8965 review).
fn make_installed_generation(root: &Path) {
    let generation = root.join(".harn/package-generations/generation-test");
    std::fs::create_dir_all(generation.join("packages")).unwrap();
    for required in ["generation.toml", "harn.lock", "lease.lock"] {
        std::fs::write(generation.join(required), "# test\n").unwrap();
    }
    std::fs::write(
        root.join(".harn/package-current.toml"),
        "schema_version = 1\ngeneration = \"generation-test\"\n",
    )
    .unwrap();
}

/// A directory no project-root walk can escape, so a fixture's observed gap is
/// its own and not the enclosing checkout's (bc#8965 review).
fn make_repository_boundary(root: &Path) -> PathBuf {
    std::fs::create_dir_all(root.join(".git")).unwrap();
    root.to_path_buf()
}

/// Build a pinned tree that satisfies the whole pinned-directory contract,
/// and return the pipelines root inside it.
///
/// Every piece here is one of the three measured failures from bc#8954: the
/// project root marker the prompt partials need, the installed package
/// generation the entry pipeline's imports resolve through, and the canonical
/// placement the pipelines derive their own data paths from. A helper that
/// wrote only `mode/auto.harn` is what let a pin be accepted and then die.
fn make_pinned_tree(root: &Path) -> PathBuf {
    std::fs::create_dir_all(root).unwrap();
    make_installed_generation(root);
    std::fs::write(
        root.join("harn.toml"),
        format!("[asset_roots]\nprompts = \"{REPO_PIPELINES_REL}\"\n"),
    )
    .unwrap();
    let generation = root.join(".harn/package-generations/test-generation");
    std::fs::create_dir_all(&generation).unwrap();
    make_repo_pipelines(root)
}

/// The defect: a release install puts pipelines under
/// `<prefix>/share/burin/pipelines` and the headless driver's resolver
/// never looked there, so `burin --version` worked and every
/// harn-delegated subcommand failed (#6410). Nothing else is present here,
/// which is exactly an installed user's machine.
#[test]
fn a_release_install_layout_resolves_with_nothing_else_present() {
    let prefix = tempfile::TempDir::new().unwrap();
    let bin = prefix.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let expected = make_pipelines_root(&prefix.path().join("share/burin/pipelines"));

    assert_eq!(
        search_pipelines_root(Some(&bin), None, None, None),
        Some((expected, PipelineRootSource::BesideExecutable))
    );
}

/// Homebrew links `bin/burin` to `libexec/burin`, and macOS reports the
/// executable as invoked. Resources live beside the real binary, so the link
/// must resolve there; read beside the link, a Homebrew install found no
/// `harn` and no provider catalog.
#[cfg(unix)]
#[test]
fn a_linked_executable_resolves_to_the_directory_of_its_target() {
    let prefix = tempfile::TempDir::new().unwrap();
    let libexec = prefix.path().join("libexec");
    let bin = prefix.path().join("bin");
    std::fs::create_dir_all(&libexec).unwrap();
    std::fs::create_dir_all(&bin).unwrap();
    std::fs::write(libexec.join("burin"), "binary").unwrap();
    std::fs::write(libexec.join("harn"), "runtime").unwrap();
    std::os::unix::fs::symlink(libexec.join("burin"), bin.join("burin")).unwrap();

    let exe = resolve_exe_link(bin.join("burin"));
    assert_eq!(exe, std::fs::canonicalize(libexec.join("burin")).unwrap());
    assert!(
        installed_resource_candidates(exe.parent().unwrap(), "harn", "harn")
            .iter()
            .any(|candidate| candidate.is_file())
    );
    // A real file is returned as given, never canonicalized.
    assert_eq!(
        resolve_exe_link(libexec.join("burin")),
        libexec.join("burin")
    );
}

/// The step the driver had and this function lacked: a binary from
/// somewhere else, run inside a burin-code checkout.
#[test]
fn a_project_root_checkout_resolves_when_the_binary_is_bare() {
    let _environment =
        crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
    let elsewhere = tempfile::TempDir::new().unwrap();
    let repo = tempfile::TempDir::new().unwrap();
    let expected = make_repo_pipelines(repo.path());

    assert_eq!(
        search_pipelines_root(Some(elsewhere.path()), Some(repo.path()), None, None),
        Some((expected, PipelineRootSource::ProjectRootWalk))
    );
}

/// The driver's last resort, now shared.
#[test]
fn a_user_installed_tree_resolves_last() {
    let elsewhere = tempfile::TempDir::new().unwrap();
    let home = tempfile::TempDir::new().unwrap();
    let expected = make_pipelines_root(&home.path().join(".burin/pipelines"));

    assert_eq!(
        search_pipelines_root(Some(elsewhere.path()), None, Some(home.path()), None),
        Some((expected, PipelineRootSource::UserInstall))
    );
}

/// The one ordering decision in the merge, and the reason for it: a binary
/// pins a harn runtime, a checkout's pipelines track main, so a release
/// binary run inside a checkout must get the tree it shipped with. The old
/// driver preferred the checkout and would have failed this.
#[test]
fn a_bundled_tree_beats_the_project_checkout() {
    let prefix = tempfile::TempDir::new().unwrap();
    let bin = prefix.path().join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let bundled = make_pipelines_root(&prefix.path().join("share/burin/pipelines"));
    let repo = tempfile::TempDir::new().unwrap();
    let checkout = make_repo_pipelines(repo.path());
    assert_ne!(bundled, checkout);

    assert_eq!(
        search_pipelines_root(Some(&bin), Some(repo.path()), None, None),
        Some((bundled, PipelineRootSource::BesideExecutable))
    );
}

/// And the escape hatch that makes the ordering safe to live with: the
/// selector env still wins over everything, which is what a contributor
/// running an installed binary against their checkout sets.
#[test]
fn the_selector_env_still_beats_a_bundled_tree() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let chosen = tempfile::TempDir::new().unwrap();
    // A complete pinned tree, not a bare `mode/auto.harn`: since bc#8954 the
    // selector is honored only for a directory a run can actually use.
    let expected = make_pinned_tree(chosen.path());
    guard.set("BURIN_PIPELINE_DIR", &expected);
    guard.remove("BURIN_PIPELINE");

    assert_eq!(resolve_pipelines_root_in(None), Some(expected));
}

/// bc#8736. A selector naming a directory that is not a pipelines root is
/// SKIPPED, and resolution continues. That is deliberate, but the skip has
/// to leave a trace or a caller that believes it pinned a tree cannot tell
/// it got another one.
#[test]
fn an_ignored_selector_is_reported_with_the_root_that_won() {
    // Deliberately NOT asserting which root won. The test binary lives
    // under `target/`, so the executable walk resolves this checkout every
    // time, which is the same reason `search_pipelines_root` is split out.
    // The claim here is that the skip is recorded, not where resolution
    // landed; precedence has its own tests above.
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let bogus = tempfile::TempDir::new().unwrap();
    guard.set("BURIN_PIPELINE_DIR", bogus.path());
    guard.remove("BURIN_PIPELINE");

    let found = resolve_pipelines_root_provenance_in(None)
        .expect("resolution continues past a bogus selector");

    // The selector did not win, and saying so is the whole point.
    assert_ne!(found.root, normalize(bogus.path().to_path_buf()));
    assert_ne!(found.source, PipelineRootSource::SelectorEnv);
    assert_eq!(found.ignored_selectors.len(), 1, "{found:?}");
    assert_eq!(found.ignored_selectors[0].name, "BURIN_PIPELINE_DIR");
    assert_eq!(
        found.ignored_selectors[0].value,
        bogus.path().display().to_string()
    );
}

/// The positive control for the case above: a VALID selector wins and is
/// named as the step that won, so "ignored" cannot be the only outcome the
/// record can express.
#[test]
fn a_valid_selector_is_reported_as_the_step_that_won() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let chosen = tempfile::TempDir::new().unwrap();
    let expected = make_pinned_tree(chosen.path());
    guard.set("BURIN_PIPELINE_DIR", &expected);
    guard.remove("BURIN_PIPELINE");

    let found = resolve_pipelines_root_provenance_in(None).expect("selector resolves");

    assert_eq!(found.source, PipelineRootSource::SelectorEnv);
    assert_eq!(found.root, expected);
    assert!(found.ignored_selectors.is_empty(), "{found:?}");
}

/// THE FALSIFIER FOR THE PROVENANCE RECORD'S LIFETIME (bc#8755 review).
///
/// The first draft stashed the resolved provenance in a process-global
/// `OnceLock` so a reporter could read it without being handed it.
/// `OnceLock::set` ignores every value after the first, so a process that
/// repinned from one tree to another executed the second and reported the
/// first: the envelope and the execution disagreed, which is the single
/// thing this record exists to rule out.
///
/// Pin A, then pin B, in one process. The second ensure must describe B.
/// Against the global this asserted A and failed.
#[test]
fn a_repin_reports_the_tree_the_second_run_pinned() {
    // Build the fixtures BEFORE taking the environment lock. Every
    // env-mutating test in this binary shares one lock, so time spent
    // holding it is time every other test waits, and a long hold widens
    // the window for any test that touches the environment unlocked.
    let tree_a = tempfile::TempDir::new().unwrap();
    let tree_b = tempfile::TempDir::new().unwrap();
    // Complete pinned trees: since bc#8954 a pin is honored only for a
    // directory a run can use, so a fixture that is just `mode/auto.harn`
    // would be refused here and prove nothing about repinning.
    let root_a = make_pinned_tree(tree_a.path());
    let root_b = make_pinned_tree(tree_b.path());
    assert_ne!(root_a, root_b, "the two fixtures must be distinguishable");

    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    guard.remove("BURIN_PIPELINE");

    guard.set("BURIN_PIPELINE_DIR", &root_a);
    let first = ensure_burin_pipeline_dir_provenance(None).expect("first pin resolves");
    assert_eq!(first.root, root_a);
    assert_eq!(first.source, PipelineRootSource::SelectorEnv);

    guard.set("BURIN_PIPELINE_DIR", &root_b);
    let second = ensure_burin_pipeline_dir_provenance(None).expect("second pin resolves");
    assert_eq!(second.root, root_b, "the repin must be what is reported");
    assert_eq!(second.source, PipelineRootSource::SelectorEnv);

    // And the pin itself followed, so execution and the report agree.
    assert_eq!(
        non_empty_env_path("BURIN_PIPELINE_DIR").map(normalize),
        Some(root_b)
    );
}

/// THE FALSIFIER FOR THE EXECUTED-PIPELINE REPORT (bc#8755 review finding
/// `cec762ff70bae670`).
///
/// `BURIN_PIPELINE` may name a standalone `.harn` file that belongs to no
/// pipelines root. `resolve_pipeline` returns that value verbatim and the
/// engine executes it. Root resolution cannot represent it, so it used to
/// file the selector under "ignored" and fall through to whichever tree
/// the search found — and the envelope then reported that tree as the
/// pipelines this run loaded, which is not a gap but a wrong answer. The
/// review workflow's root assertion would have passed on it.
///
/// Asserts the two must agree: what `resolve_pipeline` returns is what the
/// provenance names. Before the fix `executed_pipeline` did not exist, the
/// source read `executable_repo_walk`, and the file appeared only as a
/// skipped selector.
#[test]
fn a_standalone_pipeline_file_is_reported_as_what_ran() {
    let elsewhere = tempfile::TempDir::new().unwrap();
    let custom = elsewhere.path().join("custom.harn");
    std::fs::write(&custom, "// standalone custom pipeline\n").unwrap();

    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    guard.remove("BURIN_PIPELINE_DIR");
    guard.set("BURIN_PIPELINE", &custom);

    let executed = resolve_pipeline("/unrelated/project");
    let found = resolve_pipelines_root_provenance_in(None)
        .expect("resolution still finds a fallback read-root");

    assert_eq!(
        executed,
        custom.display().to_string(),
        "the explicit selector is what the engine runs",
    );
    assert_eq!(
        found.executed_pipeline.as_deref(),
        Some(normalize(custom.clone()).as_path()),
        "and the provenance must name that same file, not only a tree; got {found:?}",
    );
    assert_eq!(
        found.source,
        PipelineRootSource::StandalonePipelineFile,
        "the step must say the entry point came from outside any tree; got {found:?}",
    );
    // The fallback root is still resolved, because the sandbox needs a
    // read-root, but it must never be mistaken for the entry point.
    assert_ne!(
        found.root,
        normalize(custom.clone()),
        "a file is not a root",
    );
    assert!(
        !found
            .ignored_selectors
            .iter()
            .any(|ignored| ignored.name == "BURIN_PIPELINE"),
        "a selector the engine obeyed was not ignored; got {found:?}",
    );
}

#[test]
fn explicit_entry_wins_over_a_conflicting_directory_selector() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let dir = tempfile::TempDir::new().unwrap();
    let root = make_pinned_tree(&dir.path().join("root"));
    let other = make_pinned_tree(&dir.path().join("other"));
    guard.set("BURIN_PIPELINE_DIR", &root);
    for entry in [
        dir.path().join("custom.harn"),
        root.join("mode/custom.harn"),
    ] {
        std::fs::write(&entry, "// custom entry\n").unwrap();
        guard.set("BURIN_PIPELINE", &entry);
        let found = resolve_pipelines_root_provenance_in(None).unwrap();
        assert_eq!(
            resolve_pipeline("/unrelated/project"),
            entry.display().to_string()
        );
        assert_eq!(found.executed_pipeline, Some(normalize(entry)));
    }
    guard.set("BURIN_PIPELINE", other.join(PIPELINE_REL));
    let found = resolve_pipelines_root_provenance_in(None).unwrap();
    assert_eq!(found.root, other);
    assert_eq!(found.executed_pipeline, None);
}

/// NEGATIVE CONTROL. A `BURIN_PIPELINE` that DOES sit in a pipelines root
/// resolves to that root and reports no standalone file, so the new field
/// is earned by the odd case rather than set on every run.
#[test]
fn an_entry_file_inside_a_tree_reports_no_standalone_file() {
    let chosen = tempfile::TempDir::new().unwrap();
    let expected = make_pinned_tree(chosen.path());

    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    guard.remove("BURIN_PIPELINE_DIR");
    guard.set("BURIN_PIPELINE", expected.join(PIPELINE_REL));

    let found = resolve_pipelines_root_provenance_in(None).expect("selector resolves");

    assert_eq!(found.source, PipelineRootSource::SelectorEnv);
    assert_eq!(found.root, expected);
    assert_eq!(found.executed_pipeline, None, "{found:?}");
}

/// The project root reaches the search, which is the other half of the
/// same finding: resolving provenance without the root `resolve_pipeline`
/// is given searches a shorter list and can answer with a different tree.
#[test]
fn the_project_root_reaches_the_provenance_search() {
    let _environment =
        crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
    let repo = tempfile::TempDir::new().unwrap();
    let expected = make_repo_pipelines(repo.path());
    let elsewhere = tempfile::TempDir::new().unwrap();

    assert_eq!(
        search_pipelines_root(Some(elsewhere.path()), Some(repo.path()), None, None),
        Some((expected.clone(), PipelineRootSource::ProjectRootWalk)),
        "the project root is a precedence step, so withholding it drops a candidate",
    );
    assert_eq!(
        search_pipelines_root(Some(elsewhere.path()), None, None, None),
        None,
        "and without it there is nothing to find here",
    );
}

/// Every step must have a distinct wire name, or a reader cannot tell a
/// checkout walk from a user install and the field buys nothing.
#[test]
fn every_precedence_step_has_its_own_name() {
    let names = [
        PipelineRootSource::SelectorEnv,
        PipelineRootSource::BesideExecutable,
        PipelineRootSource::ExecutableRepoWalk,
        PipelineRootSource::ProjectRootWalk,
        PipelineRootSource::UserInstall,
        PipelineRootSource::BuildManifest,
        PipelineRootSource::StandalonePipelineFile,
    ]
    .map(PipelineRootSource::as_str);
    let mut unique = names.to_vec();
    unique.sort_unstable();
    unique.dedup();
    assert_eq!(unique.len(), names.len(), "{names:?}");
}

/// Nothing anywhere is a `None`, not a wrong guess.
#[test]
fn no_pipelines_anywhere_resolves_to_nothing() {
    let empty = tempfile::TempDir::new().unwrap();

    assert_eq!(
        search_pipelines_root(
            Some(empty.path()),
            Some(empty.path()),
            Some(empty.path()),
            Some(BuildOrigin {
                manifest_dir: empty.path(),
                output_dir: Some(empty.path()),
            }),
        ),
        None
    );
}

/// CI and some lanes put Cargo's target directory outside the checkout. A
/// test binary there is still where Cargo wrote it, so the build-time source
/// path remains its pipelines fallback; a copy moved anywhere else is not.
#[test]
fn external_cargo_target_keeps_the_build_checkout_fallback() {
    let repo = tempfile::TempDir::new().unwrap();
    let pipelines = make_repo_pipelines(repo.path());
    let manifest_dir = repo.path().join("crates/burin-tui/util");
    std::fs::create_dir_all(&manifest_dir).unwrap();
    let target = tempfile::TempDir::new().unwrap();
    let profile = target.path().join("debug");
    let test_binary_dir = profile.join("deps");
    std::fs::create_dir_all(&test_binary_dir).unwrap();
    let relocated = tempfile::TempDir::new().unwrap();
    let build = BuildOrigin {
        manifest_dir: &manifest_dir,
        output_dir: Some(&profile),
    };

    assert_eq!(
        search_pipelines_root(Some(&test_binary_dir), None, None, Some(build)),
        Some((pipelines, PipelineRootSource::BuildManifest)),
    );
    assert_eq!(
        search_pipelines_root(Some(relocated.path()), None, None, Some(build)),
        None,
        "a binary copied out of the external target must not reach the checkout",
    );
}

/// The compiled-in origin must name the profile directory Cargo actually
/// built this test binary into, whatever `CARGO_TARGET_DIR` was.
#[test]
fn this_binary_build_origin_contains_its_own_executable() {
    let build = BuildOrigin::of_this_binary().expect("cargo build origin");
    let exe = std::env::current_exe().unwrap();
    let output = build.output_dir.expect("build script OUT_DIR");
    assert!(
        normalize(exe.clone()).starts_with(normalize(output.to_path_buf())),
        "exe={} output={}",
        exe.display(),
        output.display(),
    );
}

#[test]
fn relocated_binary_cannot_use_its_build_checkout_as_a_resource_fallback() {
    let repo = tempfile::TempDir::new().unwrap();
    make_repo_pipelines(repo.path());
    let manifest_dir = repo.path().join("crates/burin-tui/util");
    std::fs::create_dir_all(&manifest_dir).unwrap();
    let installed = tempfile::TempDir::new().unwrap();
    let checkout_executable = repo.path().join("crates/burin-tui/target/release");
    std::fs::create_dir_all(&checkout_executable).unwrap();

    let build = BuildOrigin {
        manifest_dir: &manifest_dir,
        output_dir: None,
    };

    assert!(!build.contains_executable_dir(installed.path()));
    assert!(build.contains_executable_dir(&checkout_executable));

    assert_eq!(
        search_pipelines_root(Some(installed.path()), None, None, Some(build)),
        None,
        "missing installed pipelines must not load the checkout embedded at build time",
    );
}

/// The old message told an installed user to "run from the burin-code
/// repo", which is not something they can do. The replacement names the
/// paths that were actually searched.
#[test]
fn the_search_summary_names_real_locations() {
    let repo = tempfile::TempDir::new().unwrap();
    let summary = pipelines_root_search_summary(Some(repo.path()));

    assert!(summary.contains("$BURIN_PIPELINE_DIR"), "{summary}");
    assert!(summary.contains("share/burin/pipelines"), "{summary}");
    assert!(
        summary.contains(&repo.path().join(REPO_PIPELINES_REL).display().to_string()),
        "{summary}"
    );
}

#[cfg(unix)]
#[test]
fn a_link_to_home_keeps_the_same_project_boundaries() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("people/me");
    let alias = temp.path().join("link");
    fs::create_dir_all(home.join(".burin")).unwrap();
    std::os::unix::fs::symlink(&home, &alias).unwrap();
    let boundaries =
        |path: &Path| folders_that_are_no_project(temp.path(), path, &path.join(".burin"));
    assert_eq!(boundaries(&home), boundaries(&alias));
    assert!(boundaries(&alias).contains(&fs::canonicalize(temp.path().join("people")).unwrap()));
}

#[test]
fn home_dir_prefers_home_over_userprofile() {
    let guard = EnvGuard::new(&["HOME", "USERPROFILE", "BURIN_HOME"]);
    guard.set("HOME", "/home/burin");
    guard.set("USERPROFILE", "C:\\Users\\burin");
    guard.remove("BURIN_HOME");
    assert_eq!(home_dir(), Some(PathBuf::from("/home/burin")));
    assert_eq!(burin_home(), Some(PathBuf::from("/home/burin/.burin")));
}

#[test]
fn burin_home_honors_env_override() {
    let guard = EnvGuard::new(&["HOME", "BURIN_HOME"]);
    guard.set("HOME", "/home/burin");
    guard.set("BURIN_HOME", "/custom/burin-home");
    assert_eq!(burin_home(), Some(PathBuf::from("/custom/burin-home")));
}

#[test]
fn burin_home_ignores_empty_override() {
    let guard = EnvGuard::new(&["HOME", "BURIN_HOME"]);
    guard.set("HOME", "/home/burin");
    guard.set("BURIN_HOME", "");
    assert_eq!(burin_home(), Some(PathBuf::from("/home/burin/.burin")));
}

#[test]
fn config_dir_honors_override_else_falls_back_to_dot_burin() {
    let guard = EnvGuard::new(&["HOME", "BURIN_TUI_CONFIG_DIR", "BURIN_HOME"]);
    guard.set("HOME", "/home/burin");
    guard.set("BURIN_HOME", "/should/be/ignored");
    guard.set("BURIN_TUI_CONFIG_DIR", "/custom/config");
    assert_eq!(config_dir(), Some(PathBuf::from("/custom/config")));
    guard.remove("BURIN_TUI_CONFIG_DIR");
    // Falls back to ~/.burin, NOT BURIN_HOME (matches Node precedence).
    assert_eq!(config_dir(), Some(PathBuf::from("/home/burin/.burin")));
}

#[test]
fn home_dir_falls_back_to_userprofile() {
    let guard = EnvGuard::new(&["HOME", "USERPROFILE"]);
    guard.remove("HOME");
    guard.set("USERPROFILE", "C:\\Users\\burin");
    assert_eq!(home_dir(), Some(PathBuf::from("C:\\Users\\burin")));
}

#[cfg(unix)]
#[test]
fn home_dir_without_environment_resolves_the_account_home() {
    // rustup and cargo fall back to the passwd entry; the sandbox's toolchain
    // grants must anchor on the same directory.
    let resolved = home_dir_from_environment(&|_| None).expect("account home");
    // `~user` expands from the passwd entry, independent of HOME.
    let account = std::process::Command::new("sh")
        .args(["-c", "eval \"printf %s ~$(id -un)\""])
        .output()
        .unwrap();
    let account = String::from_utf8(account.stdout).unwrap();
    assert!(
        !account.is_empty() && !account.starts_with('~'),
        "{account}"
    );
    assert_eq!(resolved, PathBuf::from(account));
}

#[test]
fn resolve_pipeline_uses_override_when_set() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE"]);
    guard.set("BURIN_PIPELINE", "/tmp/custom.harn");
    assert_eq!(resolve_pipeline("/proj"), "/tmp/custom.harn");
    for mode in [
        crate::workspace_mode::WorkspaceMode::Project,
        crate::workspace_mode::WorkspaceMode::Assistant,
    ] {
        assert_eq!(
            resolve_pipeline_for_workspace("/proj", mode),
            "/tmp/custom.harn"
        );
    }
}

#[test]
fn pipeline_selection_follows_the_workspace_without_retaining_the_previous_mode() {
    use crate::workspace_mode::WorkspaceMode::{Assistant, Project};
    let guard = EnvGuard::new(&["BURIN_PIPELINE"]);
    guard.remove("BURIN_PIPELINE");
    let root = resolve_pipelines_root_in(Some(Path::new("/unrelated/project"))).unwrap();
    for (mode, entry) in [
        (Project, "mode/auto.harn"),
        (Assistant, "mode/assistant.harn"),
        (Project, "mode/auto.harn"),
    ] {
        let selected = PathBuf::from(resolve_pipeline_for_workspace("/unrelated/project", mode));
        assert_eq!(selected, root.join(entry));
        assert!(
            selected.is_file(),
            "missing selected entry: {}",
            selected.display()
        );
    }
}

#[test]
fn resolve_pipeline_ignores_empty_override() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE"]);
    guard.set("BURIN_PIPELINE", "   ");
    // Falls through to install-location resolution rather than honoring a
    // blank override.
    assert!(resolve_pipeline("/proj").ends_with(PIPELINE_REL));
}

#[test]
fn resolve_pipeline_resolves_via_install_location_under_cargo() {
    // Under `cargo test`, `resolve_pipelines_root` finds the in-checkout
    // pipelines tree (via current_exe walk-up or CARGO_MANIFEST_DIR), so a
    // bogus project root must NOT leak into the resolved path: the binary
    // works in ANY workspace, not just the one passed in.
    let guard = EnvGuard::new(&["BURIN_PIPELINE"]);
    guard.remove("BURIN_PIPELINE");
    let resolved = resolve_pipeline("/some/unrelated/user/repo");
    assert!(
        resolved.ends_with(PIPELINE_REL),
        "resolved={resolved} should end with {PIPELINE_REL}"
    );
    assert!(
        !resolved.starts_with("/some/unrelated/user/repo"),
        "resolved={resolved} must not be project-relative when a bundled \
         pipelines root is found"
    );
    assert!(
        resolved.ends_with(&format!("{REPO_PIPELINES_REL}/{PIPELINE_REL}")),
        "resolved={resolved} should anchor at the in-checkout pipelines root"
    );
}

#[test]
fn resolve_pipelines_root_finds_the_in_checkout_tree() {
    let _guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let root = resolve_pipelines_root().expect("in-checkout pipelines root");
    assert!(root.join(PIPELINE_REL).is_file());
    assert!(root.join("partials").is_dir());
}

#[test]
fn ensure_burin_pipeline_dir_exports_the_resolved_root_for_children() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    guard.remove("BURIN_PIPELINE_DIR");
    guard.remove("BURIN_PIPELINE");

    let root = ensure_burin_pipeline_dir(None).expect("in-checkout pipelines root");
    assert_eq!(
        std::env::var_os("BURIN_PIPELINE_DIR").map(PathBuf::from),
        Some(root)
    );
}

/// CLASS-ELIMINATING regression for #129: when a foreign-built
/// `burin headless` binary runs a pipeline tree from a DIFFERENT worktree
/// (the eval/host sets `BURIN_PIPELINE_DIR`), the sandbox read-root must
/// follow `BURIN_PIPELINE_DIR`, NOT the `current_exe()`-derived in-checkout
/// tree — otherwise harn throws a `tool_rejected` sandbox violation reading
/// the grounding partial and the loop dies before any edit.
#[test]
fn resolve_pipelines_root_follows_burin_pipeline_dir_over_exe_location() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);

    // Stand up a synthetic pipelines tree on a path unrelated to both the
    // test binary's location and the in-checkout tree. It only needs the
    // entry pipeline to qualify as a pipelines root.
    let dir = tempfile::TempDir::new().unwrap();
    let foreign_root = make_pinned_tree(&dir.path().join("worktree-b"));

    // The exe-derived fallback (used when the env is unset) is the
    // in-checkout tree; capture it so we can prove the env overrides it.
    let exe_derived = resolve_pipelines_root().expect("exe-derived in-checkout root");

    guard.set("BURIN_PIPELINE_DIR", &foreign_root);
    let resolved = resolve_pipelines_root().expect("env-derived pipelines root");

    let expected = std::fs::canonicalize(&foreign_root).unwrap();
    assert_eq!(
        resolved,
        expected,
        "read-root must follow BURIN_PIPELINE_DIR ({}), not the exe-derived tree ({})",
        foreign_root.display(),
        exe_derived.display()
    );
    assert_ne!(
        resolved, exe_derived,
        "the env-derived read-root must diverge from the exe-derived fallback"
    );
    // The registered read-root must canonically CONTAIN the executed
    // pipeline file (partials/lib live under the same root).
    assert!(resolved.join(PIPELINE_REL).is_file());

    // With the env unset again, resolution falls back to the exe-derived
    // in-checkout tree.
    guard.remove("BURIN_PIPELINE_DIR");
    assert_eq!(
        resolve_pipelines_root().expect("exe-derived fallback"),
        exe_derived,
        "unsetting BURIN_PIPELINE_DIR must restore the exe-derived fallback"
    );
}

/// A stale/partial `BURIN_PIPELINE_DIR` (no `mode/auto.harn`) must NOT
/// register a bogus read-root — it falls through to install-location
/// resolution.
#[test]
fn resolve_pipelines_root_ignores_invalid_burin_pipeline_dir() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let dir = tempfile::TempDir::new().unwrap();
    guard.set("BURIN_PIPELINE_DIR", dir.path());
    let resolved = resolve_pipelines_root().expect("falls back to in-checkout tree");
    assert_ne!(resolved, dir.path());
    assert!(resolved.join(PIPELINE_REL).is_file());
}

/// `BURIN_PIPELINE` (a pipeline *file*) yields its enclosing pipelines root.
#[test]
fn resolve_pipelines_root_derives_root_from_harn_pipeline_file() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let dir = tempfile::TempDir::new().unwrap();
    let foreign_root = make_pinned_tree(dir.path());
    let entry = foreign_root.join(PIPELINE_REL);

    guard.set("BURIN_PIPELINE", &entry);
    let resolved = resolve_pipelines_root().expect("env-derived pipelines root");
    assert_eq!(resolved, std::fs::canonicalize(&foreign_root).unwrap());
}

#[test]
fn harn_state_dir_defaults_to_project_harn() {
    let _guard = EnvGuard::new(&["HARN_STATE_DIR"]);
    let dir = tempfile::TempDir::new().unwrap();
    assert_eq!(harn_state_dir(dir.path()), dir.path().join(".harn"));
}

#[test]
fn harn_state_dir_preserves_explicit_override() {
    let guard = EnvGuard::new(&["HARN_STATE_DIR"]);
    guard.set("HARN_STATE_DIR", "/tmp/custom-harn-state");
    let dir = tempfile::TempDir::new().unwrap();
    assert_eq!(
        harn_state_dir(dir.path()),
        PathBuf::from("/tmp/custom-harn-state")
    );
}

#[test]
fn ensure_harn_state_dir_sets_default_without_overriding() {
    let guard = EnvGuard::new(&["HARN_STATE_DIR"]);
    let dir = tempfile::TempDir::new().unwrap();
    let default_state = dir.path().join(".harn");

    assert_eq!(ensure_harn_state_dir(dir.path()), default_state);
    assert_eq!(
        std::fs::read_to_string(default_state.join(".gitignore")).unwrap(),
        default_harn_state_gitignore()
    );
    assert_eq!(
        std::env::var_os("HARN_STATE_DIR").map(PathBuf::from),
        Some(default_state.clone())
    );

    guard.set("HARN_STATE_DIR", "/tmp/explicit-harn-state");
    assert_eq!(
        ensure_harn_state_dir(dir.path()),
        PathBuf::from("/tmp/explicit-harn-state")
    );
    assert_eq!(
        std::env::var_os("HARN_STATE_DIR").map(PathBuf::from),
        Some(PathBuf::from("/tmp/explicit-harn-state"))
    );
}

#[test]
fn default_harn_state_is_hidden_from_git_review() {
    use std::process::Command;

    let _guard = EnvGuard::new(&["HARN_STATE_DIR"]);
    let _git = crate::test_env::isolated_git();
    let dir = tempfile::TempDir::new().unwrap();
    let initialized = Command::new("git")
        .args(["init", "-q"])
        .current_dir(dir.path())
        .status()
        .expect("git must be available");
    assert!(initialized.success(), "initialize repository");

    let state_dir = ensure_harn_state_dir(dir.path());
    std::fs::write(state_dir.join("events.sqlite"), b"runtime").unwrap();

    for path in [".harn/.gitignore", ".harn/events.sqlite"] {
        let ignored = Command::new("git")
            .args(["check-ignore", "-q", path])
            .current_dir(dir.path())
            .status()
            .unwrap();
        assert!(ignored.success(), "{path} must stay out of git review");
    }
}

#[test]
fn default_harn_state_migrates_projection_visibility_on_the_writer_path() {
    use std::process::Command;

    let _guard = EnvGuard::new(&["HARN_STATE_DIR"]);
    let _git = crate::test_env::isolated_git();
    let dir = tempfile::TempDir::new().unwrap();
    let initialized = Command::new("git")
        .args(["init", "-q"])
        .current_dir(dir.path())
        .status()
        .expect("git must be available");
    assert!(initialized.success(), "initialize repository");

    std::fs::write(
        dir.path().join(".gitignore"),
        ".harn*/\n!.harn/\n.harn/*\n!.harn/fleet-projections.toml\n",
    )
    .unwrap();
    let state_dir = dir.path().join(".harn");
    std::fs::create_dir_all(&state_dir).unwrap();
    std::fs::write(
        state_dir.join(".gitignore"),
        "# Generated by Burin; local Harn runtime state.\n*\n",
    )
    .unwrap();
    std::fs::write(
        state_dir.join("fleet-projections.toml"),
        b"schema_version = 1\n",
    )
    .unwrap();
    std::fs::create_dir(state_dir.join("nested")).unwrap();
    std::fs::write(
        state_dir.join("nested/fleet-projections.toml"),
        b"schema_version = 1\n",
    )
    .unwrap();
    std::fs::write(state_dir.join("events.sqlite"), b"runtime").unwrap();

    ensure_harn_state_dir(dir.path());

    assert_eq!(
        std::fs::read_to_string(state_dir.join(".gitignore")).unwrap(),
        default_harn_state_gitignore()
    );
    let projection_ignored = Command::new("git")
        .args(["check-ignore", "-q", ".harn/fleet-projections.toml"])
        .current_dir(dir.path())
        .status()
        .unwrap();
    assert_eq!(
        projection_ignored.code(),
        Some(1),
        "the production writer must expose the fleet projection without a Git error"
    );
    let runtime_ignored = Command::new("git")
        .args(["check-ignore", "-q", ".harn/events.sqlite"])
        .current_dir(dir.path())
        .status()
        .unwrap();
    assert!(
        runtime_ignored.success(),
        "runtime state must remain hidden"
    );
    let nested_projection_ignored = Command::new("git")
        .args(["check-ignore", "-q", ".harn/nested/fleet-projections.toml"])
        .current_dir(dir.path())
        .status()
        .unwrap();
    assert!(
        nested_projection_ignored.success(),
        "the exception must expose only the state root's fleet projection"
    );
}

#[test]
fn default_harn_state_preserves_custom_rules_during_marker_migration() {
    let _guard = EnvGuard::new(&["HARN_STATE_DIR"]);
    let dir = tempfile::TempDir::new().unwrap();
    let state_dir = dir.path().join(".harn");
    std::fs::create_dir_all(&state_dir).unwrap();
    let existing = "# Generated by Burin; local Harn runtime state.\n*\n!team-local-rule\n";
    std::fs::write(state_dir.join(".gitignore"), existing).unwrap();

    ensure_harn_state_dir(dir.path());

    assert_eq!(
        std::fs::read_to_string(state_dir.join(".gitignore")).unwrap(),
        format!("{existing}{HARN_STATE_FLEET_PROJECTION_EXCEPTION}\n")
    );
}

#[test]
fn default_harn_state_moves_a_shadowed_projection_exception_to_the_end() {
    use std::process::Command;

    let _guard = EnvGuard::new(&["HARN_STATE_DIR"]);
    let _git = crate::test_env::isolated_git();
    let dir = tempfile::TempDir::new().unwrap();
    let initialized = Command::new("git")
        .args(["init", "-q"])
        .current_dir(dir.path())
        .status()
        .expect("git must be available");
    assert!(initialized.success(), "initialize repository");
    let state_dir = dir.path().join(".harn");
    std::fs::create_dir_all(&state_dir).unwrap();
    let hostile = concat!(
        "# Generated by Burin; local Harn runtime state.\n",
        "*\n",
        "!fleet-projections.toml\n",
        "fleet-projections.toml\n",
    );
    std::fs::write(state_dir.join(".gitignore"), hostile).unwrap();
    std::fs::write(
        state_dir.join("fleet-projections.toml"),
        "schema_version = 1\n",
    )
    .unwrap();
    std::fs::write(state_dir.join("events.sqlite"), "runtime").unwrap();

    let before = Command::new("git")
        .args(["check-ignore", "-q", ".harn/fleet-projections.toml"])
        .current_dir(dir.path())
        .status()
        .unwrap();
    assert!(
        before.success(),
        "the later deny rule must shadow the old exception"
    );

    ensure_harn_state_dir(dir.path());

    assert_eq!(
        std::fs::read_to_string(state_dir.join(".gitignore")).unwrap(),
        concat!(
            "# Generated by Burin; local Harn runtime state.\n",
            "*\n",
            "fleet-projections.toml\n",
            "!/fleet-projections.toml\n",
        )
    );
    let projection = Command::new("git")
        .args(["check-ignore", "-q", ".harn/fleet-projections.toml"])
        .current_dir(dir.path())
        .status()
        .unwrap();
    assert_eq!(projection.code(), Some(1), "the final exception must win");
    let runtime = Command::new("git")
        .args(["check-ignore", "-q", ".harn/events.sqlite"])
        .current_dir(dir.path())
        .status()
        .unwrap();
    assert!(runtime.success(), "runtime state must remain hidden");
}

#[test]
fn default_harn_state_preserves_a_human_ignore_file() {
    let _guard = EnvGuard::new(&["HARN_STATE_DIR"]);
    let dir = tempfile::TempDir::new().unwrap();
    let state_dir = dir.path().join(".harn");
    std::fs::create_dir_all(&state_dir).unwrap();
    std::fs::write(state_dir.join(".gitignore"), "# mine\ncache/\n").unwrap();

    ensure_harn_state_dir(dir.path());

    assert_eq!(
        std::fs::read_to_string(state_dir.join(".gitignore")).unwrap(),
        "# mine\ncache/\n"
    );
}

#[test]
fn resolve_provider_catalog_prefers_project_fixture() {
    let _guard = EnvGuard::new(&[
        "BURIN_PROVIDER_CATALOG_PATH",
        "BURIN_PROVIDER_CATALOG",
        "BURIN_PIPELINE_DIR",
        "BURIN_PIPELINE",
    ]);
    let dir = tempfile::TempDir::new().unwrap();
    crate::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let catalog = dir.path().join(REPO_PROVIDER_CATALOG_REL);
    std::fs::create_dir_all(catalog.parent().unwrap()).unwrap();
    std::fs::write(&catalog, "{}").unwrap();

    assert_eq!(
        resolve_provider_catalog_path(&dir.path().to_string_lossy()),
        std::fs::canonicalize(catalog).unwrap()
    );
}

#[test]
fn ensure_harn_providers_config_layers_project_overlay_below_user_config() {
    let _guard = EnvGuard::new(&[
        "HARN_HOST_PROVIDERS_CONFIG",
        "HARN_PROVIDERS_CONFIG",
        "BURIN_PROVIDERS_CONFIG",
    ]);
    std::env::remove_var("HARN_HOST_PROVIDERS_CONFIG");
    std::env::set_var("HARN_PROVIDERS_CONFIG", "/user/providers.toml");
    std::env::remove_var("BURIN_PROVIDERS_CONFIG");
    let dir = tempfile::TempDir::new().unwrap();
    crate::workspace_trust::declare_trusted_for_run(&dir.path().to_string_lossy());
    let providers = dir.path().join(REPO_PROVIDERS_TOML_REL);
    std::fs::create_dir_all(providers.parent().unwrap()).unwrap();
    std::fs::write(&providers, "[providers]\n").unwrap();

    ensure_harn_providers_config(&dir.path().to_string_lossy());
    assert_eq!(
        std::env::var_os("HARN_HOST_PROVIDERS_CONFIG").map(PathBuf::from),
        Some(std::fs::canonicalize(&providers).unwrap())
    );
    assert_eq!(
        std::env::var_os("HARN_PROVIDERS_CONFIG").map(PathBuf::from),
        Some(PathBuf::from("/user/providers.toml"))
    );

    std::env::set_var("HARN_HOST_PROVIDERS_CONFIG", "/custom/providers.toml");
    ensure_harn_providers_config(&dir.path().to_string_lossy());
    assert_eq!(
        std::env::var_os("HARN_HOST_PROVIDERS_CONFIG").map(PathBuf::from),
        Some(PathBuf::from("/custom/providers.toml"))
    );
}

/// bc#8963. The host resolves the pipelines root and carries it in, so a
/// confined run never derives it. The key is present even when nothing
/// resolves: an absent key is indistinguishable from "the host delivered
/// none", and a pipeline reading it would silently fall back to the
/// hard-coded project-relative guess this replaces.
#[test]
fn the_pipelines_root_is_always_delivered_as_pipeline_input() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let chosen = tempfile::TempDir::new().unwrap();
    // A complete pinned tree: since bc#8954 a pin naming a directory a run
    // cannot use is ignored, and resolution would fall through to this
    // checkout rather than the fixture this test means to deliver.
    let expected = make_pinned_tree(chosen.path());
    guard.set("BURIN_PIPELINE_DIR", &expected);
    guard.remove("BURIN_PIPELINE");

    let mut overlay = serde_json::Map::new();
    inject_pipelines_root(&mut overlay);

    assert_eq!(
        overlay
            .get("pipelines_root")
            .and_then(|value| value.as_str()),
        Some(expected.to_string_lossy().as_ref()),
    );
}

/// The same field, present and explicitly null, when no tree resolves. This
/// is the control for the assertion above: a check that only ever sees a
/// resolvable root cannot tell "always inserted" from "inserted when found".
#[test]
fn the_pipelines_root_field_is_present_even_with_no_tree() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    guard.remove("BURIN_PIPELINE_DIR");
    guard.remove("BURIN_PIPELINE");

    let mut overlay = serde_json::Map::new();
    inject_pipelines_root(&mut overlay);

    assert!(overlay.contains_key("pipelines_root"), "{overlay:?}");
}

/// bc#8954, requirement 2. A pinned copy with no `harn.toml` above it is the
/// first thing a `cp -R` of the bundled pipelines produces. Harn resolves
/// `@partials/...` against the nearest project root, so with none the run
/// dies inside `template.render` with "has no project root" — after the model
/// budget is already committed. The refusal names the marker.
#[test]
fn a_pinned_tree_without_a_project_root_is_refused_by_name() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let pinned = tempfile::TempDir::new().unwrap();
    // The fixture owns its own repository boundary, so this asserts the
    // fixture's missing marker rather than whatever project happens to
    // enclose the temp directory.
    make_repository_boundary(pinned.path());
    let root = make_repo_pipelines(pinned.path());
    guard.set("BURIN_PIPELINE_DIR", &root);
    guard.remove("BURIN_PIPELINE");

    let refusal = check_pinned_pipeline_dir().expect_err("an unusable pin is refused");

    assert_eq!(refusal.selector, "BURIN_PIPELINE_DIR");
    let requirements = refusal
        .missing
        .iter()
        .map(|gap| gap.requirement)
        .collect::<Vec<_>>();
    assert!(requirements.contains(&"project root marker"), "{refusal:?}");
    assert!(refusal.message().contains("harn.toml"), "{refusal:?}");
}

/// bc#8954, requirement 3. With the marker added, the next run died on the
/// entry pipeline's package imports, which resolve through the project root's
/// installed generations. An EMPTY `package-generations` directory is the
/// state before `harn install`, and it reads as present to a bare `is_dir`,
/// so this asserts the empty case specifically.
#[test]
fn a_pinned_tree_without_an_installed_generation_is_refused_by_name() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let pinned = tempfile::TempDir::new().unwrap();
    make_repository_boundary(pinned.path());
    std::fs::write(pinned.path().join("harn.toml"), "# test\n").unwrap();
    // The state a directory-entry check accepted: a generation directory that
    // exists and carries none of the artifacts an import resolves through.
    std::fs::create_dir_all(
        pinned
            .path()
            .join(".harn/package-generations/generation-test"),
    )
    .unwrap();
    std::fs::write(
        pinned.path().join(".harn/package-current.toml"),
        "schema_version = 1\ngeneration = \"generation-test\"\n",
    )
    .unwrap();
    let root = make_repo_pipelines(pinned.path());
    guard.set("BURIN_PIPELINE_DIR", &root);
    guard.remove("BURIN_PIPELINE");

    let refusal = check_pinned_pipeline_dir().expect_err("an unusable pin is refused");

    let gap = refusal
        .missing
        .iter()
        .find(|gap| gap.requirement == "installed package generation")
        .unwrap_or_else(|| panic!("{refusal:?}"));
    // The refusal names the first artifact an import would have needed, not
    // the directory whose mere existence used to be the whole check.
    assert!(
        gap.path.ends_with("generation-test/generation.toml"),
        "{refusal:?}"
    );
}

/// bc#8954, requirement 4. A complete tree parked anywhere but the canonical
/// project-relative location still fails, because the pipelines derive their
/// own data and prompt paths from that literal path. That surfaced as a
/// sandbox violation, which names neither the cause nor the fix.
#[test]
fn a_pinned_tree_the_manifest_does_not_point_at_is_refused_by_name() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let pinned = tempfile::TempDir::new().unwrap();
    make_repository_boundary(pinned.path());
    make_installed_generation(pinned.path());
    // The checkout's own manifest, copied beside a tree parked somewhere else:
    // exactly the dogfood copy from bc#8954. Harn reads partials from the
    // declared path, so the pinned tree is never the one serving prompts.
    std::fs::write(
        pinned.path().join("harn.toml"),
        format!("[asset_roots]\nprompts = \"{REPO_PIPELINES_REL}\"\n"),
    )
    .unwrap();
    let root = make_pipelines_root(&pinned.path().join("pipelines"));
    guard.set("BURIN_PIPELINE_DIR", &root);
    guard.remove("BURIN_PIPELINE");

    let refusal = check_pinned_pipeline_dir().expect_err("an unusable pin is refused");

    let gap = refusal
        .missing
        .iter()
        .find(|gap| gap.requirement == "declared prompt asset root")
        .unwrap_or_else(|| panic!("{refusal:?}"));
    assert!(gap.path.ends_with(REPO_PIPELINES_REL), "{refusal:?}");
}

/// THE SHIPPED-LAYOUT CONTROL. The Linux AppImage pins
/// `<AppDir>/usr/share/burin/pipelines`, a bundle whose own manifest declares
/// `prompts = "pipelines"` and sits one level above the tree
/// (`npm/cli/tools/runtime-package.mjs`, staged by
/// `scripts/release/build-linux-appimage.sh`). A literal
/// `Sources/BurinCore/Resources/pipelines` rule refuses that, which would
/// mean the shipped binary exits before `--version`.
#[test]
fn the_packaged_bundle_layout_is_accepted() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let appdir = tempfile::TempDir::new().unwrap();
    let bundle = appdir.path().join("usr/share/burin");
    std::fs::create_dir_all(&bundle).unwrap();
    std::fs::write(
        bundle.join("harn.toml"),
        "[asset_roots]\npartials = \"pipelines/partials\"\nprompts = \"pipelines\"\n",
    )
    .unwrap();
    make_installed_generation(&bundle);
    let root = make_pipelines_root(&bundle.join("pipelines"));
    guard.set("BURIN_PIPELINE_DIR", &root);
    guard.remove("BURIN_PIPELINE");

    assert_eq!(check_pinned_pipeline_dir(), Ok(()));
}

/// A manifest that declares no prompt root says nothing about where the tree
/// belongs, so placement is not a gap. Inventing a requirement from silence
/// is how a check starts refusing correct layouts.
#[test]
fn a_manifest_with_no_declared_prompt_root_does_not_refuse_placement() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let pinned = tempfile::TempDir::new().unwrap();
    make_repository_boundary(pinned.path());
    make_installed_generation(pinned.path());
    std::fs::write(pinned.path().join("harn.toml"), "[package]\nname = \"x\"\n").unwrap();
    let root = make_pipelines_root(&pinned.path().join("anywhere"));
    guard.set("BURIN_PIPELINE_DIR", &root);
    guard.remove("BURIN_PIPELINE");

    assert_eq!(check_pinned_pipeline_dir(), Ok(()));
}

/// bc#8954's quieter sibling, now loud. A pin at a directory with no mode
/// entry used to be skipped in silence, so the caller ran a different tree
/// than the one it named.
#[test]
fn a_pinned_tree_without_the_mode_entry_is_refused_instead_of_skipped() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let empty = tempfile::TempDir::new().unwrap();
    guard.set("BURIN_PIPELINE_DIR", empty.path());
    guard.remove("BURIN_PIPELINE");

    let refusal = check_pinned_pipeline_dir().expect_err("an unusable pin is refused");

    assert!(
        refusal
            .missing
            .iter()
            .any(|gap| gap.requirement == "mode entry"),
        "{refusal:?}"
    );
}

/// THE POSITIVE CONTROL. A refusal that fires on everything is not a check.
/// A complete pinned tree passes, and no gap is reported for it.
#[test]
fn a_complete_pinned_tree_is_accepted() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let pinned = tempfile::TempDir::new().unwrap();
    let root = make_pinned_tree(pinned.path());
    guard.set("BURIN_PIPELINE_DIR", &root);
    guard.remove("BURIN_PIPELINE");

    assert_eq!(check_pinned_pipeline_dir(), Ok(()));
    assert!(pinned_pipeline_gaps(&root).is_empty());
}

/// No pin set is not a refusal. The other resolution steps are a different
/// contract: a release install beside the executable carries no project root
/// marker and no package generation, and must keep working.
#[test]
fn no_pin_is_not_refused() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    guard.remove("BURIN_PIPELINE_DIR");
    guard.remove("BURIN_PIPELINE");

    assert_eq!(check_pinned_pipeline_dir(), Ok(()));
}

/// The reporting defect this issue was filed for: `pipeline_root.source` read
/// `selector_env` in all three broken states, so the field added to verify a
/// pin gave a green read on a configuration that could not run.
#[test]
fn an_unusable_pin_is_not_reported_as_the_step_that_won() {
    let guard = EnvGuard::new(&["BURIN_PIPELINE_DIR", "BURIN_PIPELINE"]);
    let pinned = tempfile::TempDir::new().unwrap();
    let root = make_repo_pipelines(pinned.path());
    guard.set("BURIN_PIPELINE_DIR", &root);
    guard.remove("BURIN_PIPELINE");

    let found = resolve_pipelines_root_provenance_in(None)
        .expect("resolution continues past an unusable pin");

    assert_ne!(found.source, PipelineRootSource::SelectorEnv);
    assert_ne!(found.root, root);
    let ignored = found
        .ignored_selectors
        .iter()
        .find(|ignored| ignored.name == "BURIN_PIPELINE_DIR")
        .unwrap_or_else(|| panic!("{found:?}"));
    assert!(ignored.reason.contains("project root marker"), "{found:?}");
}

/// Harn reads provider settings once, so a folder trusted later needs a new
/// start of Burin, and the person is told so.
#[test]
fn trusting_a_folder_with_provider_settings_asks_for_a_restart() {
    let _guard = EnvGuard::new(&["HARN_HOST_PROVIDERS_CONFIG", "BURIN_PROVIDERS_CONFIG"]);
    let dir = tempfile::TempDir::new().unwrap();
    let root = dir.path().to_string_lossy().into_owned();
    let providers = dir.path().join(REPO_PROVIDERS_TOML_REL);
    std::fs::create_dir_all(providers.parent().unwrap()).unwrap();
    std::fs::write(&providers, "[providers]\n").unwrap();

    ensure_harn_providers_config(&root);
    assert_ne!(
        std::env::var_os("HARN_HOST_PROVIDERS_CONFIG").map(PathBuf::from),
        Some(std::fs::canonicalize(&providers).unwrap())
    );
    assert!(!providers_config_needs_restart(&root));
    crate::workspace_trust::declare_trusted_for_run(&root);
    assert!(providers_config_needs_restart(&root));
}
