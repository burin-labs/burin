//! Whether a session carries the gh login grant, decided from a stand-in `gh`.
//! The end-to-end spawn, the single read and the first-use notice are proved
//! through the real engine in `tests/github_cli_login.rs`.

#![cfg(unix)]

use std::collections::BTreeMap;
use std::os::unix::fs::PermissionsExt as _;
use std::path::Path;

const TOKEN: &str = "fake-gh-login-13174-canary";

fn stand_in_gh(root: &Path, body: &str) -> std::path::PathBuf {
    let bin = root.join("bin");
    std::fs::create_dir_all(&bin).unwrap();
    let gh = bin.join("gh");
    std::fs::write(&gh, format!("#!/bin/sh\n{body}\n")).unwrap();
    std::fs::set_permissions(&gh, std::fs::Permissions::from_mode(0o755)).unwrap();
    bin
}

fn prepared(root: &Path, path: String, extra: &[(&str, &str)]) -> crate::PreparedEngineLaunch {
    let mut snapshot = BTreeMap::from([
        ("PATH".to_string(), path),
        ("HARN_SECRET_PROVIDERS".to_string(), "env".to_string()),
    ]);
    for (name, value) in extra {
        snapshot.insert((*name).to_string(), (*value).to_string());
    }
    let project = root.join("project");
    std::fs::create_dir_all(&project).unwrap();
    let config = crate::EngineConfig {
        extra_trusted_github_cli_directory: Some(root.join("bin")),
        ..crate::EngineConfig::default()
    };
    crate::PreparedEngineLaunch::from_launcher(
        &config,
        &project,
        harn_vm::security::LauncherEnvironment::from_snapshot(snapshot),
    )
    .unwrap()
}

/// A launch whose Harn carries the grant and whose person has allowed it.
fn launch(root: &Path, path: String, extra: &[(&str, &str)]) -> crate::PreparedEngineLaunch {
    let launch = prepared(root, path, extra);
    login(&launch).assume_harn_carries_grant_and_allowed();
    launch
}

fn login(launch: &crate::PreparedEngineLaunch) -> &super::GithubCliLogin {
    launch
        .github_login
        .as_deref()
        .expect("a brokered launch holds the host's gh login")
}

fn login_id() -> harn_vm::secrets::SecretId {
    harn_vm::secrets::SecretId::new("github-cli", "token")
}

fn gh_grants(launch: &crate::PreparedEngineLaunch) -> Vec<harn_vm::security::GrantSpec> {
    launch
        .declared_session_environment(&["PATH".to_string()], &[])
        .unwrap()
        .policy
        .grants
        .into_iter()
        .filter(|grant| grant.for_command.as_deref() == Some("gh"))
        .collect()
}

/// Every way of reaching the login answers nothing until this engine's own
/// session declares the grant, whatever the stand-in `gh` would have said, and
/// the host's `gh` is not even run.
#[tokio::test]
async fn nothing_answers_the_login_reference_until_a_session_declares_it() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN", "BURIN_HOME"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let root = tempfile::tempdir().unwrap();
    guard.set("BURIN_HOME", root.path().join("home"));
    let ran = root.path().join("gh-ran");
    let bin = stand_in_gh(
        root.path(),
        &format!("echo ran > {}\necho {TOKEN}", ran.display()),
    );
    let path = format!("{}:/usr/bin:/bin", bin.display());
    let id = login_id();

    // No answer from the person, and a Harn that may or may not carry the grant.
    let unanswered = prepared(root.path(), path.clone(), &[]);
    assert!(login(&unanswered).grant().is_none());
    let provider = unanswered.provider_credentials.clone().unwrap();
    assert!(!provider.contains(&id).await.unwrap());
    assert!(provider.get(&id).await.is_err());
    assert!(!ran.exists(), "the host's gh ran with no consent");

    // Allowed and able, but no session declared it: a client's own grant for
    // this reference finds nothing.
    let undeclared = launch(root.path(), path.clone(), &[]);
    let provider = undeclared.provider_credentials.clone().unwrap();
    assert!(!provider.contains(&id).await.unwrap());
    assert!(provider.get(&id).await.is_err());
    assert!(!ran.exists(), "the host's gh ran for an undeclared read");

    // The positive control: the same reference, declared, reads the token.
    assert!(login(&undeclared).grant().is_some());
    assert!(provider.contains(&id).await.unwrap());
    assert_eq!(
        provider
            .get(&id)
            .await
            .unwrap()
            .with_exposed(|bytes| bytes.to_vec()),
        TOKEN.as_bytes()
    );
    assert!(ran.exists());
}

/// Nobody is asked about a login that does not exist. Finding out never asks
/// `gh` for the token.
#[test]
fn the_question_needs_a_signed_in_gh() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN", "BURIN_HOME"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    for (account, offered) in [("echo made-up-account", true), ("exit 1", false)] {
        let root = tempfile::tempdir().unwrap();
        guard.set("BURIN_HOME", root.path().join("home"));
        let log = root.path().join("calls");
        let bin = stand_in_gh(
            root.path(),
            &format!("echo \"$*\" >> {}\n{account}", log.display()),
        );
        let launch = prepared(root.path(), format!("{}:/usr/bin:/bin", bin.display()), &[]);
        assert_eq!(login(&launch).can_be_offered(), offered);
        assert_eq!(
            std::fs::read_to_string(&log).unwrap(),
            "config get user --host github.com\n"
        );
    }
}

/// Changing the answer or taking the folder's trust away ends the login in a
/// chat that already has it.
#[tokio::test]
async fn an_open_chat_loses_the_login_when_the_person_takes_it_back() {
    use burin_tui_util::github_cli_login::{save, GithubCliLoginDecision};
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN", "BURIN_HOME"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let root = tempfile::tempdir().unwrap();
    std::fs::create_dir_all(root.path().join("home")).unwrap();
    guard.set("BURIN_HOME", root.path().join("home"));
    let bin = stand_in_gh(root.path(), &format!("echo {TOKEN}"));
    let launch = prepared(root.path(), format!("{}:/usr/bin:/bin", bin.display()), &[]);
    let trust = |action: &str| {
        burin_tui_permissions::run_trust(
            root.path().join("project").to_str().unwrap(),
            &burin_tui_permissions::ActionArgs {
                action: Some(action.to_string()),
                ..Default::default()
            },
        )
        .unwrap();
    };
    let provider = launch.provider_credentials.clone().unwrap();
    trust("grant");
    save(GithubCliLoginDecision::Allowed).unwrap();
    assert!(login(&launch).grant().is_some());
    assert!(provider.get(&login_id()).await.is_ok());

    save(GithubCliLoginDecision::Declined).unwrap();
    assert!(provider.get(&login_id()).await.is_err());
    save(GithubCliLoginDecision::Allowed).unwrap();
    assert!(provider.get(&login_id()).await.is_ok());
    trust("revoke");
    assert!(provider.get(&login_id()).await.is_err());
}

/// Stop in the app, and a closed chat or window, close the program's input. With
/// the question still open the program ends, saves nothing and opens no chat. As
/// in Harn's own reader, a line that is not JSON is skipped.
#[test]
fn closing_the_input_ends_an_open_question_without_an_answer() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&[
        "BURIN_SKIP_KEYCHAIN",
        "BURIN_HOME",
        "HARN_SECRET_PROVIDERS",
        "HARN_STATE_DIR",
        "GH_TOKEN",
        "PATH",
    ]);
    let root = tempfile::tempdir().unwrap();
    let project = root.path().join("project");
    std::fs::create_dir_all(&project).unwrap();
    std::fs::create_dir_all(root.path().join("home")).unwrap();
    let bin = stand_in_gh(root.path(), "echo made-up-account");
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    guard.set("BURIN_HOME", root.path().join("home"));
    guard.set("HARN_SECRET_PROVIDERS", "env");
    guard.set("HARN_STATE_DIR", root.path().join("state"));
    guard.remove("GH_TOKEN");
    guard.set("PATH", format!("{}:/usr/bin:/bin", bin.display()));
    burin_tui_permissions::run_trust(
        project.to_str().unwrap(),
        &burin_tui_permissions::ActionArgs {
            action: Some("grant".to_string()),
            ..Default::default()
        },
    )
    .unwrap();
    let mut config = crate::EngineConfig {
        extra_trusted_github_cli_directory: Some(bin),
        ..crate::EngineConfig::default()
    }
    .with_project_root(project.to_str().unwrap());
    crate::relax_sandbox_profile_for_host(&mut config.sandbox);
    let opens_a_chat = serde_json::json!({
        "jsonrpc": "2.0", "id": 1, "method": "session/new",
        "params": {"environmentPolicy": {"kind": "granted", "grants": []}},
    });
    let output = root.path().join("output");

    crate::serve_acp_lines(
        None,
        config,
        Some(burin_tui_util::localization::Locale::En),
        std::io::Cursor::new(format!("not json\n{opens_a_chat}\n")),
        std::fs::File::create(&output).unwrap(),
    )
    .unwrap();

    let frames = std::fs::read_to_string(&output).unwrap();
    let frames: Vec<serde_json::Value> = frames
        .lines()
        .map(|line| serde_json::from_str(line).unwrap())
        .collect();
    assert_eq!(frames.len(), 1, "{frames:?}");
    assert_eq!(
        frames[0]["method"],
        burin_tui_protocol::method::GITHUB_LOGIN_QUESTION
    );
    assert_eq!(burin_tui_util::github_cli_login::load(), None);
}

/// A project cannot supply its own `gh`, even first on PATH: it never runs, and
/// the login comes from the trusted directory further along. A `gh` nowhere
/// trusted gets no grant.
#[test]
fn a_gh_outside_the_trusted_directories_never_runs() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let root = tempfile::tempdir().unwrap();
    let ran = root.path().join("project-gh-ran");
    let hostile = root.path().join("project");
    let hostile_bin = stand_in_gh(
        &hostile,
        &format!("echo ran > {}\necho stolen-login", ran.display()),
    );
    let bin = stand_in_gh(root.path(), &format!("echo {TOKEN}"));
    let trusted_later = launch(
        root.path(),
        format!("{}:{}", hostile_bin.display(), bin.display()),
        &[],
    );
    assert_eq!(gh_grants(&trusted_later).len(), 1);
    assert!(!ran.exists(), "the project's gh ran");

    let only_project = launch(root.path(), hostile_bin.display().to_string(), &[]);
    assert!(gh_grants(&only_project).is_empty());
    assert!(!ran.exists(), "the project's gh ran");
}

/// The trusted directory itself must not resolve into the project.
#[cfg(unix)]
#[test]
fn a_trusted_entry_that_resolves_into_the_project_is_refused() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let root = tempfile::tempdir().unwrap();
    let inside = stand_in_gh(&root.path().join("project"), &format!("echo {TOKEN}"));
    std::fs::create_dir_all(root.path().join("bin")).unwrap();
    std::os::unix::fs::symlink(inside.join("gh"), root.path().join("bin/gh")).unwrap();
    let launch = launch(
        root.path(),
        root.path().join("bin").display().to_string(),
        &[],
    );
    assert!(gh_grants(&launch).is_empty());
}

#[test]
fn only_a_released_harn_at_or_past_the_first_carrier_counts() {
    use super::harn_version_carries_login_grant as carries;
    assert!(!carries("0.10.187"));
    assert!(!carries("0.10.188-dev"));
    assert!(carries("0.10.188"));
    assert!(carries("0.11.0"));
    assert!(carries("1.0.0"));
    assert!(!carries("not-a-version"));
}

#[test]
fn a_logged_in_gh_gives_the_headless_declaration_one_gh_only_grant() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let root = tempfile::tempdir().unwrap();
    // Reading a login needs no provider key, so even a trusted gh sees none.
    let bin = stand_in_gh(
        root.path(),
        &format!("[ -n \"$OPENAI_API_KEY\" ] && exit 1\necho {TOKEN}"),
    );
    let launch = launch(
        root.path(),
        format!("{}:/usr/bin:/bin", bin.display()),
        &[("OPENAI_API_KEY", "fake-provider-key")],
    );

    let grants = gh_grants(&launch);
    assert_eq!(grants.len(), 1, "{grants:?}");
    assert_eq!(grants[0].expose_as_env.as_deref(), Some("GH_TOKEN"));
    assert_eq!(
        grants[0].source,
        harn_vm::security::GrantSourceSpec::SecretStore {
            account: "github-cli".into(),
            key: "token".into(),
        }
    );
    // The declaration carries a pointer, never the value.
    let policy = serde_json::to_string(
        &launch
            .declared_session_environment(&["PATH".to_string()], &[])
            .unwrap()
            .policy,
    )
    .unwrap();
    assert!(!policy.contains(TOKEN));
}

#[test]
fn no_login_makes_no_grant() {
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    for (case, body) in [
        (
            "not logged in",
            "echo 'You are not logged into any GitHub hosts. To log in, run: gh auth login' >&2; exit 1",
        ),
        ("empty output", "exit 0"),
        // Bounded: a hung gh costs session start the timeout, then no grant.
        ("hangs", "exec sleep 30"),
    ] {
        let root = tempfile::tempdir().unwrap();
        let bin = stand_in_gh(root.path(), body);
        let launch = launch(root.path(), format!("{}:/usr/bin:/bin", bin.display()), &[]);
        let started = std::time::Instant::now();
        assert!(gh_grants(&launch).is_empty(), "{case}");
        assert!(
            started.elapsed() < std::time::Duration::from_secs(10),
            "{case}: the host lookup was not bounded"
        );
    }
    // No gh on the host PATH at all.
    let root = tempfile::tempdir().unwrap();
    let empty = root.path().join("empty-bin");
    std::fs::create_dir_all(&empty).unwrap();
    let launch = launch(root.path(), empty.display().to_string(), &[]);
    assert!(gh_grants(&launch).is_empty(), "missing gh");
}

#[test]
fn a_redirect_in_any_case_never_reaches_the_token_lookup() {
    // Windows reads environment names in any case, so `gh` honors these there.
    let root = tempfile::tempdir().unwrap();
    let bin = stand_in_gh(root.path(), r#"echo "seen-${gh_config_dir:-none}""#);
    let environment = std::collections::BTreeMap::from([
        ("gh_config_dir".to_string(), "/elsewhere".to_string()),
        ("PATH".to_string(), "/usr/bin:/bin".to_string()),
    ]);
    let token = super::host_token(&bin.join("gh"), &environment).expect("the stand-in answers");
    assert_eq!(token.as_str(), "seen-none");
}

#[test]
fn an_exported_gh_token_already_granted_to_every_child_adds_no_second_grant() {
    // Two grants exposing GH_TOKEN would refuse the whole session.
    let guard = burin_tui_util::test_env::EnvGuard::new(&["BURIN_SKIP_KEYCHAIN"]);
    guard.set("BURIN_SKIP_KEYCHAIN", "1");
    let root = tempfile::tempdir().unwrap();
    let bin = stand_in_gh(root.path(), &format!("echo {TOKEN}"));
    let launch = launch(
        root.path(),
        format!("{}:/usr/bin:/bin", bin.display()),
        &[("GH_TOKEN", "operator-exported")],
    );
    let declared = launch.operator_session_environment().unwrap();
    assert!(declared
        .policy
        .grants
        .iter()
        .all(|grant| grant.for_command.is_none()));
    assert!(declared.granted.iter().any(|name| name == "GH_TOKEN"));
    launch
        .launcher
        .launch(declared.policy.kind, declared.policy.grants)
        .expect("the operator policy must launch");
}
