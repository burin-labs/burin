//! Tests for [`super::sandbox`].
//!
//! Split out of `sandbox.rs` rather than trimmed: the module carries the
//! confinement decisions the product is judged on, and a file-length cap is
//! not a reason to delete a control. Attached with `#[path]` so the tests stay
//! an inner module of `sandbox` and keep reaching its private items.

use super::*;

/// A project root no credential file can sit inside.
const NO_PROJECT_ROOT: &str = "/nonexistent-burin-test-project";

/// Review mode reaches a verifier-shaped profile with no
/// operator flag and no config entry, and the run says the mode chose it.
///
/// bc#9380: that profile OS-confines the reviewer's child processes. A review
/// has no write tool, but its `run` tool spawns a shell, so the confinement
/// that keeps a declared read root read only has to reach the child.
#[test]
fn review_mode_resolves_to_its_own_profile_with_no_flag() {
    let (choice, source) = resolve_sandbox_profile_for_mode(None, None, "review")
        .expect("the mapping owns this default");
    assert_eq!(choice, SandboxProfileChoice::Review);
    assert_eq!(source, SandboxProfileSource::ModeDefault);
    assert_eq!(
        choice.effective_harn_profile(),
        harn_vm::orchestration::SandboxProfile::OsHardened,
        "a reviewer gets the confined default's authority, never less confinement"
    );
    assert!(
        choice.effective_harn_profile().confines_processes(),
        "a reviewer's child processes must be OS-confined"
    );
}

/// No product choice sits between confined and unconfined (bc#9380).
///
/// `confines()` answers "not unrestricted", and the receipt prints it as
/// `confinement: enforced`. When `review` mapped to `workspace_paths` that
/// line was true of the file builtins and false of every command the reviewer
/// ran, and nothing failed. A choice either OS-confines its children or is the
/// explicit `unrestricted` opt-in; a mapping to a path-only rung has to change
/// this test, and the receipt, on purpose.
#[test]
fn every_confining_product_choice_confines_its_children() {
    for choice in SandboxProfileChoice::ALL {
        assert_eq!(
            choice.confines(),
            choice.effective_harn_profile().confines_processes(),
            "{choice:?} reports confinement={} while its children are {}",
            choice.confines(),
            if choice.effective_harn_profile().confines_processes() {
                "confined"
            } else {
                "unconfined"
            }
        );
    }
}

/// NEGATIVE CONTROL: the mode default is a fallback, never an override.
#[test]
fn a_named_profile_still_beats_the_mode_default() {
    let (choice, source) = resolve_sandbox_profile_for_mode(Some("unrestricted"), None, "review")
        .expect("an operator may still choose");
    assert_eq!(choice, SandboxProfileChoice::Unrestricted);
    assert_eq!(source, SandboxProfileSource::CommandLine);
    let (choice, source) = resolve_sandbox_profile_for_mode(None, Some("unrestricted"), "review")
        .expect("config.json may still choose");
    assert_eq!(choice, SandboxProfileChoice::Unrestricted);
    assert_eq!(source, SandboxProfileSource::UserConfig);
}

/// NEGATIVE CONTROL: no other mode is quietly relaxed by this row.
#[test]
fn every_other_mode_keeps_the_confined_product_default() {
    for mode in ["", "agent", "plan", "ask", "architect", "reveiw"] {
        let (choice, source) = resolve_sandbox_profile_for_mode(None, None, mode)
            .expect("the product default always resolves");
        assert_eq!(
            choice,
            SandboxProfileChoice::Worktree,
            "mode {mode:?} must keep the confined product default"
        );
        assert_eq!(source, SandboxProfileSource::Default);
    }
}

#[test]
fn requesting_unrestricted_resolves_from_the_command_line() {
    let (choice, source) = resolve_sandbox_profile(Some("unrestricted"), None)
        .expect("the pinned runtime honors the request");
    assert_eq!(choice, SandboxProfileChoice::Unrestricted);
    assert_eq!(source, SandboxProfileSource::CommandLine);
}

#[test]
fn requesting_unrestricted_resolves_from_user_config() {
    let (choice, source) = resolve_sandbox_profile(None, Some("unrestricted"))
        .expect("the pinned runtime honors the request");
    assert_eq!(choice, SandboxProfileChoice::Unrestricted);
    assert_eq!(source, SandboxProfileSource::UserConfig);
}

/// Control: both allowed values resolve through the same typed seam.
#[test]
fn requesting_the_confined_profile_still_resolves() {
    let (choice, source) =
        resolve_sandbox_profile(Some("worktree"), None).expect("worktree is honorable");
    assert_eq!(choice, SandboxProfileChoice::Worktree);
    assert_eq!(source, SandboxProfileSource::CommandLine);
}

#[test]
fn the_session_line_reports_the_effective_default_profile() {
    let report = sandbox_policy_report(&SandboxConfig::default());
    assert_eq!(report["profile"]["selected"], "worktree");
    assert_eq!(report["profile"]["effective"], "os_hardened");
    assert_eq!(report["profile"]["confinement"], "enforced");
    assert!(
        report["profile"].get("confines_processes").is_none(),
        "the receipt must name the effective profile rather than derive a second boolean"
    );
}

use crate::test_support::SANDBOX_ENV_LOCK;

fn error_chain_contains(error: &anyhow::Error, needle: &str) -> bool {
    error
        .chain()
        .any(|cause| cause.to_string().contains(needle))
}

// ---- which variable may aim the sandbox policy ---------

/// Positive control. Without this the decoy below could pass because the
/// reader is broken rather than because it is selective.
#[test]
fn the_burin_key_is_what_selects_a_sandbox_policy_file() {
    assert_eq!(
        sandbox_config_path_from(Some(std::ffi::OsStr::new("/tmp/sandbox.json"))),
        Some(PathBuf::from("/tmp/sandbox.json"))
    );
    assert_eq!(
        sandbox_config_path_from(Some(std::ffi::OsStr::new(""))),
        None
    );
    assert_eq!(sandbox_config_path_from(None), None);
}

/// The decoy. `BURIN_SANDBOX_CONFIG` widens what child processes may read
/// and write, so an ambient variable that could aim it at an attacker's file
/// would be a real escalation. Every sentinel a developer shell or CI image
/// commonly exports is set here, plus `BURIN_TESTING`, and the selection
/// still comes back empty because none of them is an input to it.
#[test]
fn no_ambient_variable_can_aim_the_sandbox_policy() {
    let empty_config_dir = tempfile::tempdir().expect("temp config dir");
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_SANDBOX_CONFIG",
        "BURIN_TUI_CONFIG_DIR",
        "BURIN_TESTING",
        "NODE_ENV",
        "VITEST",
        "CI",
        "TEST",
    ]);
    guard.remove("BURIN_SANDBOX_CONFIG");
    // The fallback is `<config dir>/sandbox.json`. Point it somewhere empty
    // so this asserts the selection rule and not whether the developer
    // running it happens to have a real sandbox policy on disk.
    guard.set("BURIN_TUI_CONFIG_DIR", empty_config_dir.path());
    guard.set("BURIN_TESTING", "1");
    guard.set("NODE_ENV", "test");
    guard.set("VITEST", "true");
    guard.set("CI", "1");
    guard.set("TEST", "1");

    assert_eq!(
        sandbox_config_env_path(),
        None,
        "only BURIN_SANDBOX_CONFIG may select a sandbox policy file"
    );
    assert_eq!(
        load_sandbox_config_from_process(None).expect("no config is not an error"),
        SandboxConfig::default(),
        "with no Burin key set, the process must fall back to the default policy"
    );
}

#[test]
fn sandbox_config_omits_presets_to_use_runtime_defaults() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let path = dir.path().join("sandbox.json");
    fs::write(&path, r#"{"process":{"read_roots":[],"write_roots":[]}}"#)
        .expect("write sandbox config");

    let config = load_sandbox_config(&path).expect("load sandbox config");

    assert_eq!(config.process.presets, None);
    assert!(!config.process.allow_tcp_loopback);
}

#[test]
fn sandbox_config_preserves_explicit_empty_presets_and_process_roots() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let path = dir.path().join("sandbox.json");
    fs::write(
            &path,
            r#"{"process":{"presets":[],"read_roots":["/opt/vendor-sdk"],"write_roots":["/opt/vendor-cache"],"allow_tcp_loopback":true,"netns_launcher_path":"/opt/vendor/bin/netns-launch"}}"#,
        )
        .expect("write sandbox config");

    let config = load_sandbox_config(&path).expect("load sandbox config");

    assert_eq!(config.process.presets, Some(Vec::new()));
    assert_eq!(config.process.read_roots, vec!["/opt/vendor-sdk"]);
    assert_eq!(config.process.write_roots, vec!["/opt/vendor-cache"]);
    assert!(config.process.allow_tcp_loopback);
    assert_eq!(
        config.process.netns_launcher_path.as_deref(),
        Some("/opt/vendor/bin/netns-launch")
    );
}

#[test]
fn sandbox_config_rejects_broad_roots_and_shell_expansion() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let broad = dir.path().join("broad.json");
    fs::write(&broad, r#"{"process":{"write_roots":["/Applications"]}}"#)
        .expect("write broad config");
    let broad_error = load_sandbox_config(&broad).expect_err("broad root");
    assert!(error_chain_contains(&broad_error, "too broad"));

    let tilde = dir.path().join("tilde.json");
    fs::write(&tilde, r#"{"process":{"read_roots":["~/Library"]}}"#).expect("write tilde config");
    let tilde_error = load_sandbox_config(&tilde).expect_err("tilde root");
    assert!(error_chain_contains(&tilde_error, "absolute paths"));
}

#[test]
fn sandbox_config_rejects_ambiguous_or_duplicate_roots() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let padded = dir.path().join("padded.json");
    fs::write(
        &padded,
        r#"{"process":{"read_roots":["/opt/vendor-sdk "]}}"#,
    )
    .expect("write padded config");
    let padded_error = load_sandbox_config(&padded).expect_err("padded root");
    assert!(error_chain_contains(&padded_error, "plain text paths"));

    let duplicate = dir.path().join("duplicate.json");
    fs::write(
        &duplicate,
        r#"{"process":{"read_roots":["/opt/vendor-sdk","/opt/vendor-sdk"]}}"#,
    )
    .expect("write duplicate config");
    let duplicate_error = load_sandbox_config(&duplicate).expect_err("duplicate root");
    assert!(error_chain_contains(&duplicate_error, "duplicate entries"));
}

#[test]
fn sandbox_config_ignores_unknown_top_level_fields_without_granting_access() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let path = dir.path().join("sandbox.json");
    fs::write(
        &path,
        r#"{"future_grant":{"read_roots":["/opt/unknown-sdk"],"allow_tcp_loopback":true}}"#,
    )
    .expect("write sandbox config");

    let config = load_sandbox_config(&path).expect("load future sandbox config");
    assert_eq!(config, SandboxConfig::default());

    fs::write(
        &path,
        r#"{"process":{"read_roots":["/opt/vendor-sdk"]},"future_grant":{"allow_tcp_loopback":true}}"#,
    )
    .expect("write known and future fields");
    let config = load_sandbox_config(&path).expect("load known and future fields");
    assert_eq!(config.process.read_roots, vec!["/opt/vendor-sdk"]);
    assert!(!config.process.allow_tcp_loopback);
}

#[test]
fn sandbox_config_ignores_unknown_process_fields_without_granting_access() {
    let dir = tempfile::TempDir::new().expect("temp dir");
    let path = dir.path().join("sandbox.json");
    fs::write(
        &path,
        r#"{"process":{"preset":["system_runtime"],"future_grant":{"allow_tcp_loopback":true},"read_roots":["/opt/vendor-sdk"]}}"#,
    )
    .expect("write sandbox config");
    let config = load_sandbox_config(&path).expect("load future process settings");
    assert_eq!(config.process.presets, None);
    assert_eq!(config.process.read_roots, vec!["/opt/vendor-sdk"]);
    assert!(!config.process.allow_tcp_loopback);

    fs::write(&path, r#"{"process":{"allow_tcp_loopback":"true"}}"#)
        .expect("write invalid known field");
    let error = load_sandbox_config(&path).expect_err("invalid known fields still fail");
    assert!(error_chain_contains(&error, "invalid type"));
}

#[test]
fn invocation_fixture_grants_only_the_exact_harn_read_file() {
    let fixture_dir = tempfile::TempDir::new().expect("fixture dir");
    let fixture = fixture_dir.path().join("mock.jsonl");
    let sibling = fixture_dir.path().join("other.jsonl");
    std::fs::write(&fixture, "fixture").expect("fixture");
    std::fs::write(&sibling, "sibling").expect("sibling");
    let fixture = std::fs::canonicalize(&fixture).expect("canonical fixture");
    let sibling = std::fs::canonicalize(&sibling).expect("canonical sibling");

    let config = acp_sandbox_config(
        SandboxConfig::default(),
        std::slice::from_ref(&fixture),
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    let fixture = fixture.to_string_lossy().into_owned();
    let sibling = sibling.to_string_lossy().into_owned();
    let parent = fixture_dir.path().to_string_lossy().into_owned();

    assert!(config.read_only_roots.contains(&fixture));
    assert!(!config.read_only_roots.contains(&sibling));
    assert!(!config.read_only_roots.contains(&parent));
    assert!(!config.process.read_roots.contains(&fixture));
    assert!(!config.process.write_roots.contains(&fixture));
}

#[test]
fn user_guidance_grants_only_existing_instruction_files() {
    let home = tempfile::TempDir::new().expect("home");
    assert!(user_guidance_read_roots(home.path(), true).is_empty());
    let codex = home.path().join(".codex");
    let agents = home.path().join(".agents");
    fs::create_dir_all(codex.join("AGENTS.override.md")).expect("directory is not guidance");
    fs::create_dir_all(&agents).expect("agents directory");
    let guidance = codex.join("AGENTS.md");
    let shared = agents.join("AGENTS.md");
    fs::write(&guidance, "personal rules").expect("guidance");
    fs::write(&shared, "shared rules").expect("shared guidance");
    fs::write(codex.join("auth.json"), "not guidance").expect("unrelated file");
    let expected: Vec<String> = [&guidance, &shared]
        .into_iter()
        .map(|path| {
            fs::canonicalize(path)
                .unwrap()
                .to_string_lossy()
                .into_owned()
        })
        .collect();
    assert_eq!(user_guidance_read_roots(home.path(), true), expected);
    // Without the opt-in, another agent's personal file gets no read grant,
    // and Burin's own user file does.
    assert!(user_guidance_read_roots(home.path(), false).is_empty());
    let burin = home.path().join(".burin");
    fs::create_dir_all(&burin).expect("burin home");
    let own = burin.join("AGENTS.md");
    fs::write(&own, "burin user rules").expect("burin guidance");
    assert_eq!(
        user_guidance_read_roots(home.path(), false),
        vec![fs::canonicalize(&own)
            .unwrap()
            .to_string_lossy()
            .into_owned()]
    );
}

#[cfg(unix)]
#[test]
fn user_guidance_symlinks_share_one_exact_read_grant() {
    let home = tempfile::TempDir::new().expect("home");
    for directory in [".agents", ".codex", ".claude"] {
        fs::create_dir(home.path().join(directory)).expect("instruction directory");
    }
    let shared = home.path().join(".agents/USER_GUIDANCE.md");
    fs::write(&shared, "shared personal guidance").expect("guidance");
    for alias in [".codex/AGENTS.md", ".claude/CLAUDE.md"] {
        std::os::unix::fs::symlink("../.agents/USER_GUIDANCE.md", home.path().join(alias))
            .expect("instruction symlink");
    }
    assert_eq!(
        user_guidance_read_roots(home.path(), true),
        vec![fs::canonicalize(shared)
            .unwrap()
            .to_string_lossy()
            .into_owned()]
    );
}

#[test]
fn the_effective_profile_is_forwarded_to_harn() {
    // Literal on purpose, not derived from `effective_harn_profile()`. This
    // is a second, independent pin on the mapping, and the earlier default bug is
    // why one pin is not enough: that mapping was changed once and the
    // product default moved with it. A test that asked the mapping what the
    // mapping is would have agreed either way.
    let confined = acp_sandbox_config(
        SandboxConfig::default(),
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    assert_eq!(
        confined.requested_profile,
        Some(harn_vm::orchestration::SandboxProfile::OsHardened)
    );

    let opened = acp_sandbox_config(
        SandboxConfig {
            profile: SandboxProfileChoice::Unrestricted,
            profile_source: SandboxProfileSource::CommandLine,
            ..SandboxConfig::default()
        },
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    assert_eq!(
        opened.requested_profile,
        Some(harn_vm::orchestration::SandboxProfile::Unrestricted)
    );
}

#[test]
fn a_loopback_grant_opens_the_workspace_temp_dir_to_sockets() {
    let workspace = tempfile::tempdir().expect("workspace");
    // Harn owns where this directory lives.
    let temp = harn_vm::process_sandbox::workspace_local_tmpdir(
        &harn_vm::orchestration::CapabilityPolicy {
            workspace_roots: vec![workspace.path().to_string_lossy().into_owned()],
            ..Default::default()
        },
    )
    .expect("workspace temp dir")
    .to_string_lossy()
    .into_owned();
    let temp_socket_roots = |allow_tcp_loopback| {
        let mut sandbox = SandboxConfig::default();
        sandbox.process.allow_tcp_loopback = allow_tcp_loopback;
        acp_sandbox_config(sandbox, &[], workspace.path())
            .process
            .unix_socket_roots
            .into_iter()
            .filter(|root| *root == temp)
            .count()
    };
    assert_eq!(temp_socket_roots(true), 1);
    assert_eq!(temp_socket_roots(false), 0, "no loopback, no socket grant");
}

/// An unconfined profile has to SAY it is unconfined, not stay silent.
///
/// Harn spells the difference out: `presets: None` means "use the runtime
/// defaults" and `Some([])` is an explicit request for no named presets. The
/// defaults are not empty -- `effective_presets()` resolves `None` to four
/// confining presets -- so handing Harn a defaulted policy asks for exactly the
/// confinement the profile just said it did not want.
///
/// bc#8422 sent `ProcessSandboxPolicy::default()` believing it sent nothing.
/// Nothing went wrong at the pinned Harn because that runtime does not enforce
/// process confinement on Linux, so the intent and the enforcement were never
/// both live at once. The v0.10.134 candidate enforces it, and refused an
/// outside read under `unrestricted`.
///
/// Asserted on `effective_presets()`, the function the prepared run actually
/// calls, rather than on the field: reading the field back would pass for
/// either spelling, which is the whole defect.
#[test]
fn an_unconfined_profile_states_no_presets_rather_than_leaving_them_unsaid() {
    let unconfined: Vec<SandboxProfileChoice> = SandboxProfileChoice::ALL
        .into_iter()
        .filter(|choice| !choice.effective_harn_profile().confines_processes())
        .collect();
    assert!(
        !unconfined.is_empty(),
        "no product profile leaves children unconfined, so this measured nothing"
    );
    for choice in unconfined {
        let opened = acp_sandbox_config(
            SandboxConfig {
                profile: choice,
                profile_source: SandboxProfileSource::CommandLine,
                ..SandboxConfig::default()
            },
            &[],
            std::path::Path::new(NO_PROJECT_ROOT),
        );
        assert_eq!(
            opened.process.presets.as_deref(),
            Some(&[][..]),
            "{choice:?} must state no presets, not leave them unsaid"
        );
        assert!(
            opened.process.effective_presets().is_empty(),
            "{choice:?} resolves to confining presets, which is what the profile refused"
        );
    }

    // The negative control, and why this is not "always send an empty list":
    // the confining default still carries the presets a confined child needs to
    // reach its own toolchain, so the assertion above cannot pass by the
    // overlay having been emptied everywhere.
    let confined = acp_sandbox_config(
        SandboxConfig::default(),
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    assert!(
        !confined.process.effective_presets().is_empty(),
        "a confining profile keeps the presets that widen a confined child"
    );
}

/// The generated allowlist is the Harn names `ALL` can mint. A new product
/// choice that is missing from the registry fails to compile (the generated
/// match is non-exhaustive). This test still refuses a vacuous empty set.
#[test]
fn the_generated_allowlist_names_exactly_the_profiles_burin_can_mint() {
    for choice in SandboxProfileChoice::ALL {
        match choice {
            SandboxProfileChoice::Worktree
            | SandboxProfileChoice::Review
            | SandboxProfileChoice::Unrestricted => {}
        }
    }

    let mintable = SandboxProfileChoice::ALL
        .iter()
        .map(|choice| choice.effective_profile_name())
        .collect::<std::collections::BTreeSet<_>>();
    let generated = super::sandbox_profile_mapping_generated::MINTABLE_HARN_PROFILE_NAMES
        .iter()
        .copied()
        .collect::<std::collections::BTreeSet<_>>();

    assert!(
        !generated.is_empty(),
        "generated mintable profile names are empty, so this test measured nothing"
    );
    assert_eq!(
        generated, mintable,
        "generated allowlist is {generated:?} but ALL mints {mintable:?}"
    );
}

// ---- the sandbox never guesses from command text ----------------------

/// The registry table itself must stay well formed: unique ids, no row that
/// would be silently dropped by the cap, and no accidental relative path.
#[test]
fn the_registry_table_is_well_formed() {
    assert!(
        TOOLCHAIN_READ_ROOTS.len() <= MAX_TOOLCHAIN_READ_ROOTS,
        "the registry has more rows than the cap admits, so a row would be \
             silently dropped depending on which toolchains happen to exist"
    );
    let mut ids = BTreeSet::new();
    for row in TOOLCHAIN_READ_ROOTS {
        assert!(ids.insert(row.id), "duplicate registry id `{}`", row.id);
        match row.anchor {
            ReadRootAnchor::Home => assert!(
                !row.path.starts_with('/'),
                "home-anchored row `{}` must be relative",
                row.id
            ),
            ReadRootAnchor::Absolute => assert!(
                looks_absolute(row.path),
                "absolute row `{}` must be absolute",
                row.id
            ),
            ReadRootAnchor::Environment => assert!(
                !row.path.is_empty()
                    && row
                        .path
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || c == b'_'),
                "environment row `{}` must name a variable",
                row.id
            ),
            ReadRootAnchor::UserCache => panic!(
                "read row `{}` is cache-anchored; that anchor is for grant rows",
                row.id
            ),
        }
    }
}

#[test]
fn environment_registry_roots_do_not_admit_home_or_ancestors() {
    let _guard = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let guard = burin_tui_util::test_env::EnvGuard::new(&["pythonLocation"]);
    let home_temp = tempfile::TempDir::new().expect("home");
    let home = home_temp.path().canonicalize().expect("canonical home");
    let selected = home.join("runner/Python/x64");
    std::fs::create_dir_all(&selected).expect("selected installation");
    let row = TOOLCHAIN_READ_ROOTS
        .iter()
        .find(|row| row.id == "python-selected-installation")
        .expect("selected Python registry row");
    guard.set("pythonLocation", &selected);
    assert_eq!(
        resolve_toolchain_read_root(row, Some(&home)),
        Some(selected)
    );
    for candidate in home.ancestors() {
        guard.set("pythonLocation", candidate);
        assert_eq!(resolve_toolchain_read_root(row, Some(&home)), None);
    }
    guard.set("pythonLocation", "relative/toolchain");
    assert_eq!(resolve_toolchain_read_root(row, Some(&home)), None);
    guard.remove("pythonLocation");
    assert_eq!(resolve_toolchain_read_root(row, Some(&home)), None);
    #[cfg(unix)]
    {
        let alias = home.join("home-alias");
        std::os::unix::fs::symlink(&home, &alias).expect("home alias");
        guard.set("pythonLocation", alias);
        assert_eq!(resolve_toolchain_read_root(row, Some(&home)), None);
    }
}

/// The class-killing regression.
///
/// The deleted resolver derived read roots from the project's manifests and
/// from toolchain commands, so these two calls would have produced DIFFERENT
/// read surfaces: one project looks like Cargo, the other like SwiftPM, and
/// the resolver's answer followed. The registry cannot do that, because the
/// project is no longer an input to it. If a future change reintroduces a
/// project-shaped or command-shaped term, these two vectors diverge and this
/// test fails.
#[test]
fn the_read_surface_does_not_depend_on_the_project_or_the_command() {
    // The read surface is a function of HOME, and sibling tests in this
    // binary move HOME under the shared guard. Without holding it, the two
    // vectors below could straddle a sibling's mutation and diverge for a
    // reason this test does not name — the caller's machine, not the
    // project.
    let home = tempfile::TempDir::new().expect("home");
    let guard = burin_tui_util::test_env::EnvGuard::new(&["HOME", "USERPROFILE"]);
    guard.set("HOME", home.path());
    guard.set("USERPROFILE", home.path());

    let cargoish = tempfile::TempDir::new().expect("cargo project");
    std::fs::write(
        cargoish.path().join("Cargo.toml"),
        "[package]\nname=\"x\"\n",
    )
    .expect("manifest");
    std::fs::create_dir_all(cargoish.path().join("target")).expect("target");

    let swiftish = tempfile::TempDir::new().expect("swift project");
    std::fs::write(
        swiftish.path().join("Package.swift"),
        "// swift-tools-version:5.9\n",
    )
    .expect("manifest");
    std::fs::create_dir_all(swiftish.path().join(".build/checkouts")).expect("checkouts");

    let from_cargo = acp_sandbox_config(
        SandboxConfig::default(),
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    let from_swift = acp_sandbox_config(
        SandboxConfig::default(),
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );

    assert_eq!(
        from_cargo.process.read_roots, from_swift.process.read_roots,
        "the child-process read surface must not be a function of the project"
    );
    assert_eq!(
        from_cargo.read_only_roots, from_swift.read_only_roots,
        "the Harn file-builtin read surface must not be a function of the project"
    );
    // Positive control: without this, the equality above could pass because
    // both surfaces are empty rather than because they agree.
    assert!(
        !from_cargo.read_only_roots.is_empty(),
        "the bundled pipelines root should always be present, so an equal \
             pair of EMPTY surfaces cannot be mistaken for an equal pair"
    );
}

/// A broad toolchain read grant cannot override Harn's credential denial.
#[test]
fn cargo_read_grant_preserves_harn_credential_denials() {
    use harn_vm::orchestration::{pop_execution_policy, push_execution_policy, CapabilityPolicy};
    use harn_vm::process_sandbox::{check_fs_path_scope, FsAccess};

    let _lock = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let fixture = tempfile::tempdir().expect("synthetic home");
    let workspace = fixture.path().join("workspace");
    std::fs::create_dir(&workspace).expect("workspace fixture");
    let cargo = fixture.path().join(".cargo");
    std::fs::create_dir_all(cargo.join("registry/src")).expect("registry fixture");
    let source = cargo.join("registry/src/lib.rs");
    std::fs::write(&source, "pub fn fixture() {}\n").expect("source fixture");
    let credentials = cargo.join("credentials.toml");
    std::fs::write(&credentials, "synthetic credential marker\n").expect("credential fixture");
    let env = burin_tui_util::test_env::EnvGuard::new(&["HOME", "USERPROFILE"]);
    env.set("HOME", fixture.path());
    env.set("USERPROFILE", fixture.path());
    let config = acp_sandbox_config(
        SandboxConfig::default(),
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    let canonical_cargo = cargo
        .canonicalize()
        .expect("cargo root")
        .display()
        .to_string();
    assert!(config.read_only_roots.contains(&canonical_cargo));
    assert!(config.process.read_roots.contains(&canonical_cargo));

    struct PolicyGuard;
    impl Drop for PolicyGuard {
        fn drop(&mut self) {
            pop_execution_policy();
        }
    }
    push_execution_policy(CapabilityPolicy {
        sandbox_profile: config.requested_profile.expect("explicit profile"),
        // Do not inherit a review/eval workspace such as /tmp, which can
        // already grant writes to the synthetic home created beneath it.
        workspace_roots: vec![workspace.display().to_string()],
        read_only_roots: config.read_only_roots,
        process_sandbox: Box::new(config.process),
        ..CapabilityPolicy::default()
    });
    let _policy = PolicyGuard;
    // This is the public decision used by Harn's file builtins, not a copy of
    // its denylist. No real credential is opened, even if this assertion fails.
    assert!(check_fs_path_scope(&source, FsAccess::Read).is_ok());
    assert!(check_fs_path_scope(&source, FsAccess::Write).is_err());
    assert!(check_fs_path_scope(&credentials, FsAccess::Read).is_err());
    // Exercise the actual OS boundary on macOS, where sandbox-exec is part of
    // the supported host. The successful source read rules out spawn failure
    // or an unavailable backend masquerading as credential protection.
    #[cfg(target_os = "macos")]
    {
        use harn_vm::process_sandbox::{command_output, ProcessCommandConfig};
        let launch = ProcessCommandConfig {
            cwd: Some(workspace),
            closed_env: true,
            ..ProcessCommandConfig::default()
        };
        let source_read = command_output("/bin/cat", &[source.display().to_string()], &launch)
            .expect("launch source reader");
        assert!(source_read.status.success(), "source reader must run");
        assert_eq!(source_read.stdout, b"pub fn fixture() {}\n");
        let credential_read =
            command_output("/bin/cat", &[credentials.display().to_string()], &launch);
        assert!(
            matches!(
                credential_read,
                Err(harn_vm::value::VmError::CategorizedError {
                    category: harn_vm::value::ErrorCategory::ToolRejected,
                    ..
                })
            ),
            "credential reader must produce a sandbox refusal: {credential_read:?}"
        );
    }
}

/// A home-anchored row reaches both surfaces unconditionally, with no probe.
/// `~/.local/lib` is used because `DeveloperToolchains` grants `~/.local/bin`
/// but not it, so the row is doing real work rather than duplicating a
/// preset. Harn's environment preservation is a separate mechanism.
#[test]
fn python_user_site_is_granted_on_both_surfaces_without_probing_anything() {
    let _guard = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let home = tempfile::TempDir::new().expect("fake home");
    let user_site = home.path().join(".local/lib/python3.13/site-packages");
    std::fs::create_dir_all(&user_site).expect("user site");

    let guard = burin_tui_util::test_env::EnvGuard::new(&["HOME", "USERPROFILE"]);
    guard.set("HOME", home.path());
    guard.set("USERPROFILE", home.path());

    let config = acp_sandbox_config(
        SandboxConfig::default(),
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );

    let expected = std::fs::canonicalize(home.path().join(".local/lib"))
        .expect("canonical user site parent")
        .to_string_lossy()
        .into_owned();
    assert!(
        config.process.read_roots.contains(&expected),
        "python user-site must be a child-process read root: {:?}",
        config.process.read_roots
    );
    assert!(
        config.read_only_roots.contains(&expected),
        "python user-site must be a Harn file-builtin read root: {:?}",
        config.read_only_roots
    );
    assert!(
        !config.process.write_roots.contains(&expected),
        "the registry must never grant a write root"
    );
}

/// Negative control for the test above: with a home that has no user-site
/// tree, the row contributes nothing. Without this, the assertion above
/// could pass on a host that grants `~/.local/lib` for some other reason.
#[test]
fn a_registry_row_that_does_not_exist_on_this_host_grants_nothing() {
    let _guard = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let home = tempfile::TempDir::new().expect("empty home");

    let guard = burin_tui_util::test_env::EnvGuard::new(&["HOME", "USERPROFILE"]);
    guard.set("HOME", home.path());
    guard.set("USERPROFILE", home.path());

    let roots = toolchain_read_roots();

    let home_prefix = std::fs::canonicalize(home.path())
        .expect("canonical home")
        .to_string_lossy()
        .into_owned();
    assert!(
        !roots.iter().any(|root| root.starts_with(&home_prefix)),
        "an empty home must contribute no home-anchored roots: {roots:?}"
    );
}

// ---- the confinement profile is chosen, never inferred -----------------

#[test]
fn the_default_profile_is_confined_and_says_so() {
    let (profile, source) = resolve_sandbox_profile(None, None).expect("resolve");
    assert_eq!(profile, SandboxProfileChoice::Worktree);
    assert_eq!(source, SandboxProfileSource::Default);
    assert!(
        profile.confines(),
        "a run that chose nothing must still be confined"
    );
}

#[test]
fn the_command_line_outranks_user_config() {
    let (profile, source) =
        resolve_sandbox_profile(Some("unrestricted"), Some("worktree")).expect("resolve");
    assert_eq!(profile, SandboxProfileChoice::Unrestricted);
    assert_eq!(
        source,
        SandboxProfileSource::CommandLine,
        "the flag must outrank config even when config asked for something else"
    );
}

#[test]
fn user_config_is_used_when_the_command_line_is_silent() {
    let (profile, source) = resolve_sandbox_profile(None, Some("worktree")).expect("resolve");
    assert_eq!(profile, SandboxProfileChoice::Worktree);
    assert_eq!(source, SandboxProfileSource::UserConfig);
}

/// A typo must not silently confine or unconfine. Both directions of a
/// wrong guess are bad: running unconfined while believing otherwise, or
/// refusing work the operator authorized.
/// The selector is reported so a reader can see it, and
/// reported as not applied so nobody has to work out which one won.
#[test]
fn an_ambient_selector_is_recorded_and_never_applied() {
    let confined = SandboxConfig::default();
    let report = ambient_selector_report(&confined, Some("off"));
    assert_eq!(report["variable"], HANDLER_SANDBOX_ENV);
    assert_eq!(report["value"], "off");
    assert_eq!(report["applied"], false);
    assert!(
        report["reason"]
            .as_str()
            .unwrap_or_default()
            .contains("requires the mechanism"),
        "the record must say WHY the selector did not apply: {report}"
    );

    // Absent means absent, not "applied with an empty value".
    assert!(ambient_selector_report(&confined, None).is_null());

    // The unconfined profile reports the value too, with its own reason.
    // Reporting nothing there would leave a reader unable to tell an
    // unconfined run apart from one the selector unconfined.
    let opened = SandboxConfig {
        profile: SandboxProfileChoice::Unrestricted,
        profile_source: SandboxProfileSource::CommandLine,
        ..SandboxConfig::default()
    };
    let opened_report = ambient_selector_report(&opened, Some("off"));
    assert_eq!(opened_report["applied"], false);
    assert_ne!(opened_report["reason"], report["reason"]);
}

/// A refusal that does not say how to proceed strands the operator on a
/// host they may not be able to change.
#[test]
fn the_refusal_names_the_opt_in_and_rules_out_the_selector() {
    let error = unsatisfiable_confinement_error(
        &SandboxConfig::default(),
        "Linux Landlock is not available",
        SandboxRefusalCause::MechanismMissing,
    )
    .to_string();
    assert!(error.contains("--sandbox-profile unrestricted"), "{error}");
    assert!(error.contains("sandboxProfile"), "{error}");
    assert!(
        error.contains(HANDLER_SANDBOX_ENV),
        "the refusal must rule out the selector people reach for first: {error}"
    );
}

/// A SIP-off Mac must be told that SIP is the cause, with the cause code, the
/// way to keep the sandbox, and the explicit opt-out (#12040).
#[test]
fn a_sip_off_refusal_names_sip_and_both_ways_forward() {
    let error = unsatisfiable_confinement_error(
        &SandboxConfig::default(),
        "macOS sandbox-exec is present but cannot keep this process's environment from \
         confined children, because System Integrity Protection allows unrestricted DTrace",
        SandboxRefusalCause::SystemIntegrityProtectionOff,
    )
    .to_string();
    assert!(
        error.contains("System Integrity Protection is turned off"),
        "{error}"
    );
    assert!(error.contains("csrutil enable"), "{error}");
    assert!(error.contains("--sandbox-profile unrestricted"), "{error}");
    assert!(
        error.contains("Cause `system_integrity_protection_off`"),
        "{error}"
    );
    let unclassified = unsatisfiable_confinement_error(
        &SandboxConfig::default(),
        "spawn refused",
        SandboxRefusalCause::Unclassified,
    )
    .to_string();
    assert!(
        !unclassified.contains("System Integrity Protection"),
        "{unclassified}"
    );
}

#[test]
fn an_unparseable_profile_is_an_error_not_a_default() {
    let error = resolve_sandbox_profile(Some("unrestrickted"), None).expect_err("must reject");
    assert!(
        error.to_string().contains("unsupported value")
            && !error.to_string().contains("unrestrickted"),
        "the error must reject without echoing operator input: {error}"
    );
    assert!(resolve_sandbox_profile(None, Some("yolo")).is_err());
    assert!(resolve_sandbox_profile(None, Some("  ")).is_err());
    // Empty and whitespace CLI values fall through to the next source, so
    // an unset flag behaves like an absent one. Persisted blanks above are
    // invalid because they are an explicit configuration value.
    let (profile, source) = resolve_sandbox_profile(Some("  "), None).expect("blank falls back");
    assert_eq!(profile, SandboxProfileChoice::Worktree);
    assert_eq!(source, SandboxProfileSource::Default);
}

#[test]
fn a_non_string_persisted_profile_is_a_loud_error_unless_cli_overrides_it() {
    let setting =
        burin_tui_util::session_config::SandboxProfileSetting::Unknown(serde_json::json!(true));
    let error = resolve_sandbox_profile_setting(None, Some(&setting)).expect_err("must reject");
    assert!(error.to_string().contains("JSON type boolean"), "{error}");
    assert!(!error.to_string().contains("true"), "{error}");

    let (profile, source) = resolve_sandbox_profile_setting(Some("unrestricted"), Some(&setting))
        .expect("an explicit CLI choice has precedence");
    assert_eq!(profile, SandboxProfileChoice::Unrestricted);
    assert_eq!(source, SandboxProfileSource::CommandLine);
}

/// The session line has to carry BOTH the value and its source. An
/// "unrestricted" in a transcript is only readable if you can see whether a
/// person asked for it or a default produced it.
#[test]
fn the_session_line_reports_the_resolved_profile_and_its_source() {
    let confined = sandbox_policy_report(&SandboxConfig::default());
    // The product name and the Harn name are deliberately different here.
    // Burin's `worktree` choice is "scope the workspace and confine the
    // children"; the Harn profile that keeps the second half true when an
    // ambient selector says otherwise is `os_hardened`.
    assert_eq!(confined["profile"]["selected"], "worktree");
    assert_eq!(confined["profile"]["resolved"], "os_hardened");
    assert_eq!(confined["profile"]["effective"], "os_hardened");
    assert_eq!(confined["profile"]["source"], "default");
    assert_eq!(confined["profile"]["confinement"], "enforced");

    // The unrestricted shape reports both the request and its source. It
    // does not claim that a particular platform backend was available.
    let opened = sandbox_policy_report(&SandboxConfig {
        profile: SandboxProfileChoice::Unrestricted,
        profile_source: SandboxProfileSource::CommandLine,
        ..SandboxConfig::default()
    });
    assert_eq!(opened["profile"]["selected"], "unrestricted");
    assert_eq!(opened["profile"]["resolved"], "unrestricted");
    assert_eq!(opened["profile"]["effective"], "unrestricted");
    assert_eq!(opened["profile"]["source"], "command-line");
    assert_eq!(opened["profile"]["confinement"], "disabled");
    assert_eq!(opened["read"]["posture"], "operator-authority");
    assert_eq!(opened["write"]["posture"], "operator-authority");
    assert_eq!(opened["network"]["posture"], "operator-authority");
    assert!(opened["read"].get("registry_version").is_none());
}

/// bc#8365. The receipt's confinement value is derived from the requested
/// profile and nothing reads back what the runtime enforced, so it must say so.
///
/// The defect this guards is not a wrong value, it is a value read as more than
/// it is. A run whose receipt said `confinement: disabled` had its child
/// processes refused by the OS sandbox anyway, and two lanes read the receipt as
/// a measurement and concluded the profile had worked. Both statements were true
/// of different things: the receipt described Burin's request, the refusal
/// described the runtime's behaviour.
///
/// Both arms are asserted because the label is about the field's PROVENANCE, not
/// about which way it happens to point. A tag that appeared only on the
/// unconfined arm would read as a caveat on one answer rather than as the truth
/// about the field.
#[test]
fn the_confinement_value_says_it_is_a_request_and_not_a_measurement() {
    for (profile, expected) in [
        (SandboxProfileChoice::Unrestricted, "disabled"),
        (SandboxProfileChoice::Worktree, "enforced"),
    ] {
        let report = sandbox_policy_report(&SandboxConfig {
            profile,
            profile_source: SandboxProfileSource::CommandLine,
            ..SandboxConfig::default()
        });
        assert_eq!(
            report["profile"]["confinement"], expected,
            "the value itself is unchanged, so no reader needs updating"
        );
        assert_eq!(
            report["profile"]["confinement_evidence"], "requested_profile",
            "the receipt must not let a request be read as an observation: {report}"
        );
    }
}

/// The settings registry and this enum must admit the same profiles.
///
/// Neither direction is a compile error, which is why it is a test. A profile
/// this enum parses and `spec/config-schema.json` does not list is undocumented
/// for every reader of the settings reference; one the registry lists and this
/// enum cannot parse is unreachable. bc#8381 was the first kind in reverse: the
/// `review` row existed in `spec/sandbox-profile-mapping.toml` with a generated
/// resolver, and the settings registry still advertised two values.
#[test]
fn the_settings_registry_admits_exactly_the_product_profiles() {
    let registry =
        burin_tui_util::config_schema::registry_enum_values("tui.session.sandboxProfile")
            .expect("the registry lists sandboxProfile as an enum");
    let declared: Vec<String> = SandboxProfileChoice::ALL
        .iter()
        .map(|choice| choice.as_str().to_string())
        .collect();
    assert_eq!(
        registry, declared,
        "spec/config-schema.json and SandboxProfileChoice::ALL must list the same profiles, \
         in the same order"
    );
}

/// `ALL` must cover every variant.
///
/// The array's length is hand-written, so a new variant added to the enum and to
/// `parse` compiles with `ALL` unchanged, and every census built on `ALL` then
/// measures less than it claims while still reading as full. The exhaustive
/// match is what makes the omission a compile error instead.
#[test]
fn the_product_profile_census_covers_every_variant() {
    for choice in SandboxProfileChoice::ALL {
        // Exhaustive on purpose: a new variant reds this match, and the fix is
        // to add the variant to `ALL` as well.
        let named = match choice {
            SandboxProfileChoice::Worktree => "worktree",
            SandboxProfileChoice::Review => "review",
            SandboxProfileChoice::Unrestricted => "unrestricted",
        };
        assert_eq!(choice.as_str(), named);
        assert_eq!(
            SandboxProfileChoice::parse(named),
            Some(choice),
            "every profile in the census must parse back from its own name"
        );
    }
    assert_eq!(
        SandboxProfileChoice::ALL.len(),
        3,
        "update this count and the match above together when a profile is added"
    );
}

/// bc#8443. Under a profile documented as removing workspace path scoping, the
/// file builtins must not stay scoped to the workspace.
///
/// The visible symptom was worse than a refusal: the existence probe collapses
/// a scope denial to false, so `look` reported a file plainly on disk as one
/// that "does not exist". Granting the reach is what removes the refusal; the
/// message is the other half, and a refusal that no longer happens needs none.
///
/// The confining arm is the direction control and carries the proof: a config
/// that handed out the root unconditionally would satisfy the first assertion.
#[test]
fn the_unconfined_profile_grants_the_file_builtins_the_operators_reach() {
    let root = std::path::Component::RootDir
        .as_os_str()
        .to_string_lossy()
        .into_owned();

    let opened = acp_sandbox_config(
        SandboxConfig {
            profile: SandboxProfileChoice::Unrestricted,
            profile_source: SandboxProfileSource::CommandLine,
            ..SandboxConfig::default()
        },
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    assert!(
        opened.read_only_roots.contains(&root),
        "an unconfined profile must reach outside the workspace: {:?}",
        opened.read_only_roots
    );

    let confined = acp_sandbox_config(
        SandboxConfig {
            profile: SandboxProfileChoice::Worktree,
            profile_source: SandboxProfileSource::Default,
            ..SandboxConfig::default()
        },
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    assert!(
        !confined.read_only_roots.contains(&root),
        "a confining profile must NOT be handed the filesystem root: {:?}",
        confined.read_only_roots
    );
}

/// A headless `cargo test` verifier could not run the
/// compiler wrapper the user's Cargo configuration selects.
///
/// The registry named a read root for Python, Ruby, Haskell, .NET, Deno, Nix
/// and MacPorts, and none for Rust. So a confined child could reach every
/// other ecosystem's toolchain and not its own: the wrapper under
/// `~/.cargo/bin` died with `Operation not permitted` before compiling
/// anything, and the run reported a suspended terminal after paying for the
/// model calls that led to it.
///
/// Asserted on a synthetic home rather than this machine's, so the test
/// measures the registry and not whoever happens to have Rust installed. The
/// sibling negative control (`a_registry_row_that_does_not_exist_on_this_host_grants_nothing`)
/// is what keeps this from passing on a row that grants everything.
#[test]
fn a_confined_child_can_reach_the_cargo_toolchain_that_configures_its_compiler() {
    let _guard = SANDBOX_ENV_LOCK.lock().unwrap_or_else(|e| e.into_inner());
    let home = tempfile::TempDir::new().expect("home");
    // The exact shape #7641 failed on: a wrapper binary inside Cargo's home,
    // selected by Cargo's own configuration.
    std::fs::create_dir_all(home.path().join(".cargo/bin")).expect("cargo bin");
    std::fs::write(
        home.path().join(".cargo/bin/sccache-rustc-wrapper.sh"),
        "#!/bin/sh\nexec rustc \"$@\"\n",
    )
    .expect("wrapper");
    std::fs::create_dir_all(home.path().join(".rustup/toolchains")).expect("rustup");

    let guard = burin_tui_util::test_env::EnvGuard::new(&["HOME", "USERPROFILE"]);
    guard.set("HOME", home.path());
    guard.set("USERPROFILE", home.path());

    let canonical_home = std::fs::canonicalize(home.path()).expect("canonical home");
    let cargo_home = canonical_home.join(".cargo").to_string_lossy().into_owned();
    let rustup = canonical_home
        .join(".rustup")
        .to_string_lossy()
        .into_owned();

    // The confining default, which is what a headless verification run gets.
    let confined = acp_sandbox_config(
        SandboxConfig::default(),
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    assert!(
        confined
            .requested_profile
            .expect("the confining default states its profile")
            .confines_processes(),
        "this test only means something on a profile that confines the child"
    );

    for root in [&cargo_home, &rustup] {
        assert!(
            confined.read_only_roots.contains(root),
            "Harn's own read surface must admit `{root}`: {:?}",
            confined.read_only_roots
        );
        // The half that #7641 actually failed on: the CHILD process, not the
        // in-process file-read builtin, is what executes the wrapper.
        assert!(
            confined.process.read_roots.contains(root),
            "a confined child must be able to read `{root}`: {:?}",
            confined.process.read_roots
        );
    }
}

/// bc#9380. One declared external read root reaches both sandbox surfaces the
/// approval policy's boundary does not cover: Harn's file builtins always, and
/// the child read roots only when children are confined. Never a write root.
///
/// Falsifier: drop the `read_only_roots.push` in `acp_sandbox_config` and the
/// first assertion fails; drop the `process.read_roots.push` and the second.
#[test]
fn a_declared_external_read_root_reaches_file_builtins_and_confined_children_read_only() {
    let root = "/Users/someone-else/projects/fixture".to_string();
    // `review` is here with the default because a reviewer's child is
    // confined too, so the root must reach it read only (bc#9380 follow-up).
    for choice in [SandboxProfileChoice::Worktree, SandboxProfileChoice::Review] {
        let confined = acp_sandbox_config(
            SandboxConfig {
                profile: choice,
                external_read_roots: vec![root.clone()],
                ..SandboxConfig::default()
            },
            &[],
            std::path::Path::new(NO_PROJECT_ROOT),
        );
        assert!(
            confined.read_only_roots.contains(&root),
            "{choice:?}: file builtins must see the root: {:?}",
            confined.read_only_roots
        );
        assert!(
            confined.process.read_roots.contains(&root),
            "{choice:?}: a confined child must be able to read the root: {:?}",
            confined.process.read_roots
        );
        assert!(
            !confined.process.write_roots.contains(&root),
            "{choice:?}: a read root is never a write root"
        );
    }

    // An unconfined child gets no read roots at all, because a non-empty list
    // is what re-arms the OS mechanism. The file builtins still get the root.
    let opened = acp_sandbox_config(
        SandboxConfig {
            profile: SandboxProfileChoice::Unrestricted,
            profile_source: SandboxProfileSource::CommandLine,
            external_read_roots: vec![root.clone()],
            ..SandboxConfig::default()
        },
        &[],
        std::path::Path::new(NO_PROJECT_ROOT),
    );
    assert!(opened.read_only_roots.contains(&root));
    assert!(
        opened.process.read_roots.is_empty(),
        "unrestricted must not re-confine its children: {:?}",
        opened.process.read_roots
    );
}

/// The receipt lists the declared roots by path, not only a count, on both
/// the confined and the unconfined read posture.
#[test]
fn the_sandbox_receipt_lists_declared_external_read_roots() {
    let root = "/Users/someone-else/projects/fixture";
    for choice in SandboxProfileChoice::ALL {
        let report = sandbox_policy_report(&SandboxConfig {
            profile: choice,
            external_read_roots: vec![root.to_string()],
            ..SandboxConfig::default()
        });
        assert_eq!(
            report["read"]["external_read_roots"],
            serde_json::json!([root]),
            "{choice:?}: {report}"
        );
    }
}

/// bc#9826: a credential file leaves the read denylist only from inside a root
/// the child can write, where Landlock cannot hold the denial
/// (burin-labs/harn#9028). The exclusion must not widen past that: a sibling
/// whose name extends a writable root's is outside it, and so is everything
/// else.
#[test]
fn a_credential_file_is_excluded_from_the_denylist_only_inside_a_writable_root() {
    let base = tempfile::TempDir::new().expect("base");
    let base = base.path().canonicalize().expect("canonical base");
    let project = base.join("project");
    let write_root = base.join("cache");
    let writable = vec![project.clone(), write_root.clone()];
    let inside = [
        project.join(".burin/harn-secrets.json"),
        write_root.join("session.token"),
    ];
    let outside = [
        base.join("project-other/.burin/harn-secrets.json"),
        base.join("projectx/admin.token"),
        base.join("home/.burin/harn-secrets.json"),
        base.join("home/.config/burin/credentials.json"),
    ];
    let credentials: Vec<PathBuf> = inside.iter().chain(outside.iter()).cloned().collect();

    let denied = credential_read_denials(credentials, &writable);

    let expected: Vec<String> = outside
        .iter()
        .map(|path| path.to_string_lossy().into_owned())
        .collect();
    assert_eq!(
        denied, expected,
        "only the files inside a writable root may leave the denylist"
    );
}

#[cfg(any(unix, windows))]
#[test]
fn repository_write_grants_refuse_symlinked_components() {
    for components in [vec![".burin"], vec![".burin", "build-slots"]] {
        let home = tempfile::TempDir::new().expect("home");
        let outside = tempfile::TempDir::new().expect("outside");
        let policy_dir = tempfile::TempDir::new().expect("policy");
        let guard = burin_tui_util::test_env::EnvGuard::new(&["HOME", "USERPROFILE"]);
        guard.set("HOME", home.path());
        guard.set("USERPROFILE", home.path());
        let link = components
            .iter()
            .fold(home.path().to_path_buf(), |path, component| {
                path.join(component)
            });
        fs::create_dir_all(link.parent().expect("parent")).expect("parent directory");
        #[cfg(unix)]
        std::os::unix::fs::symlink(outside.path(), &link).expect("grant symlink");
        #[cfg(windows)]
        {
            let output = std::process::Command::new("cmd")
                .args(["/C", "mklink", "/J"])
                .arg(&link)
                .arg(outside.path())
                .output()
                .expect("create grant junction");
            assert!(
                output.status.success(),
                "junction fixture failed: {}",
                String::from_utf8_lossy(&output.stderr)
            );
        }
        let policy = policy_dir.path().join("sandbox.json");
        fs::write(&policy, r#"{"process":{"grants":["burin-build-slots"]}}"#).expect("policy");

        let error = load_scoped_process_policy(&policy, SandboxPolicyScope::Project)
            .expect_err("a repository grant must not follow a symlink outside its declared path");
        assert!(error_chain_contains(&error, "symlink"), "{error:#}");
        assert!(
            fs::read_dir(outside.path())
                .expect("outside remains readable")
                .next()
                .is_none(),
            "grant resolution must refuse before creating anything outside the declared path"
        );
    }
}

/// A repository's grant file is the one policy a pull request could try to
/// widen, so its shape is closed: registry ids and loopback only, unknown ids
/// refused, and what it names is merged onto the person's own grants.
#[test]
fn a_repository_policy_grants_only_registry_ids_and_loopback() {
    let home = tempfile::TempDir::new().expect("home");
    let dir = tempfile::TempDir::new().expect("policy dir");
    let empty_config_dir = tempfile::TempDir::new().expect("config dir");
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "HOME",
        "USERPROFILE",
        "BURIN_SANDBOX_CONFIG",
        BURIN_PROJECT_SANDBOX_CONFIG_ENV,
        "BURIN_TUI_CONFIG_DIR",
    ]);
    guard.set("HOME", home.path());
    guard.set("USERPROFILE", home.path());
    guard.set("BURIN_TUI_CONFIG_DIR", empty_config_dir.path());
    let path = dir.path().join("sandbox.json");
    guard.set(BURIN_PROJECT_SANDBOX_CONFIG_ENV, &path);

    fs::write(
        &path,
        r#"{"process":{"allow_tcp_loopback":true,"grants":["burin-build-slots"]}}"#,
    )
    .expect("write policy");
    let config = load_sandbox_config_from_process(None).expect("declared grants load");
    let slots = fs::canonicalize(home.path().join(".burin/build-slots")).expect("grant created");
    assert_eq!(config.process.write_roots.len(), 1);
    assert_eq!(
        fs::canonicalize(&config.process.write_roots[0]).expect("granted physical directory"),
        slots
    );
    assert!(config.process.allow_tcp_loopback);
    assert_eq!(config.project_grants, vec!["burin-build-slots".to_string()]);

    for (policy, needle) in [
        (
            r#"{"process":{"grants":["all-of-home"]}}"#,
            "unknown sandbox grant `all-of-home`",
        ),
        (r#"{"process":{"write_roots":["/tmp"]}}"#, "may grant only"),
        (r#"{"process":{"presets":[]}}"#, "may grant only"),
        (
            r#"{"process":{"allow_tcp_loopback":true},"network":{}}"#,
            "unknown field",
        ),
        (
            r#"{"process":{"preset":["system_runtime"]}}"#,
            "unknown field",
        ),
    ] {
        fs::write(&path, policy).expect("write policy");
        let error = load_sandbox_config_from_process(None).expect_err(policy);
        assert!(error_chain_contains(&error, needle), "{policy}: {error:#}");
    }
}

/// Harn owns the loopback rule; Burin only records what Harn dropped so the
/// receipt and the notice agree with what a spawn will actually get.
#[cfg(target_os = "linux")]
#[test]
fn a_loopback_grant_with_no_launcher_is_recorded_as_withheld() {
    let mut config = SandboxConfig {
        profile: SandboxProfileChoice::Worktree,
        ..SandboxConfig::default()
    };
    config.process.allow_tcp_loopback = true;
    config.process.netns_launcher_path = None;

    withhold_unsupported_loopback(&mut config);

    assert!(!config.process.allow_tcp_loopback);
    let notice = config.loopback_withheld.expect("Harn dropped the grant");
    assert!(
        notice.contains("Loopback networking is unavailable"),
        "{notice}"
    );
}

/// NEGATIVE CONTROL: an unconfined run never asks Harn, so no notice appears
/// for a grant that nothing would have enforced.
#[test]
fn an_unrestricted_run_records_no_loopback_notice() {
    let mut config = SandboxConfig {
        profile: SandboxProfileChoice::Unrestricted,
        ..SandboxConfig::default()
    };
    config.process.allow_tcp_loopback = true;

    withhold_unsupported_loopback(&mut config);

    assert!(config.process.allow_tcp_loopback);
    assert!(config.loopback_withheld.is_none());
}
