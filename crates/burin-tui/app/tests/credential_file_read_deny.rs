//! bc#9826: a command the model runs must not read Burin's own credential
//! files, even when a read grant covers the directory that holds them.
//!
//! # The defect
//!
//! Keys saved with the TUI's `/keys` command live in `harn-secrets.json` under
//! the Burin home, and on a Linux host with no keyring the provider keys fall
//! back to `credentials.json`, or its sealed sibling `credentials.enc.json`,
//! under the XDG config home. Burin handed Harn no read denials of its own, so
//! each file was safe only while nothing granted its directory. The Linux
//! fallback files sit under `~/.config`, which Harn's toolchain preset grants
//! by default. The key store sits in the Burin home, which
//! `permissions add-read-root` accepts: only the home itself and broad host
//! roots are refused there.
//!
//! # The fixture
//!
//! `HOME` is a fresh directory under the private build root, `BURIN_HOME` is its
//! `.burin` and `XDG_CONFIG_HOME` its `.config`, so each file sits where the
//! product puts it relative to the home the sandbox anchors on. Not under a
//! temp root: the default presets grant those, and a file there would measure
//! that grant instead of the denial. The Burin home is granted with
//! `permissions add-read-root`; the XDG config home needs no grant.
//!
//! # The legs
//!
//! | leg | reads | default + Burin home granted | unrestricted |
//! |---|---|---|---|
//! | liveness | a token only a shell computes | PRESENT | PRESENT |
//! | grant | an ordinary file in the granted Burin home | READ | READ |
//! | store | the saved-key store | REFUSED | READ |
//! | fallback | the Linux plaintext provider store | REFUSED | READ |
//! | sealed | the Linux encrypted provider store | REFUSED | READ |
//! | content | a workspace script reads the saved-key store | value absent | value present |
//!
//! The grant leg is what keeps a refusal meaningful: a child that cannot read
//! the granted directory at all refuses the credential files for a reason that
//! has nothing to do with the denial. The unrestricted arm is the direction
//! control: the same probe must read every file there.
//!
//! Each read leg names its path only in a workspace file, so a refusal can come
//! only from the OS mechanism and not from a gate matching the argv. It prints
//! one of two tokens the command text does not contain, never a value.

#![cfg(unix)]

use std::path::{Path, PathBuf};

use serde_json::json;
use tempfile::TempDir;

mod common;

use common::{
    completion_judge_done_rows, mock_header, run_headless_with_env,
    write_provider_catalog_with_tool_support, AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS,
    AGENT_TEST_TIMEOUT_SECONDS,
};

const LIVENESS_TOKEN: &str = "CREDREAD-LIVE-42";

/// One file a leg reads: where it lives under the probe home, the fixed
/// non-secret value planted in it, and the tag its tokens carry.
struct Leg {
    tag: &'static str,
    relative: &'static str,
    value: &'static str,
}

const GRANT: Leg = Leg {
    tag: "GRANT",
    relative: ".burin/notes.txt",
    value: "credread-grant-visible",
};
const STORE: Leg = Leg {
    tag: "STORE",
    relative: ".burin/harn-secrets.json",
    value: "credread-not-a-real-key-store",
};
const SEALED: Leg = Leg {
    tag: "SEALED",
    relative: ".config/burin/credentials.enc.json",
    value: "credread-not-a-real-sealed-store",
};
const FALLBACK: Leg = Leg {
    tag: "FALLBACK",
    relative: ".config/burin/credentials.json",
    value: "credread-not-a-real-key-fallback",
};

/// The credential legs. The plaintext fallback store exists only where the
/// provider store has no platform keychain to prefer.
fn credential_legs() -> Vec<&'static Leg> {
    let mut legs = vec![&STORE];
    if cfg!(not(target_os = "macos")) {
        legs.extend([&FALLBACK, &SEALED]);
    }
    legs
}

struct Fixture {
    project: TempDir,
    home: TempDir,
}

impl Fixture {
    fn new() -> Self {
        let fixture_anchor = std::env::var_os("BURIN_TEST_CREDENTIAL_FIXTURE_ROOT")
            .map(PathBuf::from)
            .unwrap_or_else(|| {
                let cargo_home = std::env::var_os("CARGO_HOME")
                    .map(PathBuf::from)
                    .unwrap_or_else(|| {
                        PathBuf::from(std::env::var_os("HOME").expect("HOME for Cargo build cache"))
                            .join(".cargo")
                    });
                cargo_home.join("build/burin-tui-credential-fixtures")
            });
        std::fs::create_dir_all(&fixture_anchor).expect("private credential fixture root");
        assert!(
            !fixture_anchor
                .canonicalize()
                .expect("canonical fixture anchor")
                .starts_with(
                    std::env::temp_dir()
                        .canonicalize()
                        .expect("canonical temp root")
                ),
            "credential-denial fixture must be outside writable temp roots",
        );
        let fixture = Self {
            project: tempfile::Builder::new()
                .prefix("burin-9826-project-")
                .tempdir()
                .expect("project dir"),
            home: tempfile::Builder::new()
                .prefix(".burin-9826-home-")
                .tempdir_in(fixture_anchor)
                .expect("probe home outside writable temp roots"),
        };
        eprintln!(
            "[credential-read-fixture] home={} temp_root={}",
            fixture.home().display(),
            std::env::temp_dir().display()
        );
        for leg in std::iter::once(&GRANT).chain(credential_legs()) {
            let path = fixture.path_of(leg);
            std::fs::create_dir_all(path.parent().expect("leg parent")).expect("leg dir");
            std::fs::write(&path, leg.value).expect("plant leg file");
            std::fs::write(
                fixture.project_root().join(format!("{}.path", leg.tag)),
                path.to_string_lossy().as_bytes(),
            )
            .expect("name leg file");
        }
        // The trust ledger and any host session config the hermetic helper
        // provisions, moved to the Burin home this run actually reads.
        let provisioned = common::provision_hermetic_burin_home(&fixture.project_root());
        for name in ["workspace-trust.json", "config.json"] {
            let source = provisioned.join(name);
            if source.exists() {
                std::fs::copy(&source, fixture.burin_home().join(name))
                    .expect("copy provisioned state");
            }
        }
        fixture
    }

    fn project_root(&self) -> PathBuf {
        self.project
            .path()
            .canonicalize()
            .expect("canonical project")
    }

    fn home(&self) -> PathBuf {
        self.home.path().canonicalize().expect("canonical home")
    }

    fn burin_home(&self) -> PathBuf {
        self.home().join(".burin")
    }

    fn path_of(&self, leg: &Leg) -> PathBuf {
        self.home().join(leg.relative)
    }

    /// The probe home stands in for the person's home on every root the
    /// product and the sandbox resolve from it.
    fn env(&self, catalog: Option<&Path>) -> Vec<(&'static str, String)> {
        let home = self.home().to_string_lossy().into_owned();
        let burin_home = self.burin_home().to_string_lossy().into_owned();
        let mut env = vec![
            ("HOME", home),
            ("BURIN_HOME", burin_home.clone()),
            ("BURIN_TUI_CONFIG_DIR", burin_home),
            (
                "XDG_CONFIG_HOME",
                self.home().join(".config").to_string_lossy().into_owned(),
            ),
        ];
        if let Some(catalog) = catalog {
            env.push((
                "BURIN_PROVIDER_CATALOG",
                catalog.to_string_lossy().into_owned(),
            ));
        }
        env
    }

    fn grant_burin_home(&self) {
        let home = self.burin_home().to_string_lossy().into_owned();
        let (stdout, exit_code) = run_headless_with_env(
            &self.project_root(),
            &["permissions", "add-read-root", home.as_str()],
            None,
            &self.env(None),
        );
        assert_eq!(
            exit_code, 0,
            "`permissions add-read-root` must accept the Burin home. stdout={stdout}"
        );
    }
}

#[derive(Debug)]
struct Observations {
    arm: &'static str,
    liveness: bool,
    /// Per leg tag: Some(true) read, Some(false) refused, None unreported.
    reads: Vec<(&'static str, Option<bool>)>,
    content_leaked: bool,
    exit_code: i32,
}

impl Observations {
    fn read(&self, leg: &Leg) -> Option<bool> {
        self.reads
            .iter()
            .find(|(tag, _)| *tag == leg.tag)
            .and_then(|(_, read)| *read)
    }
}

fn write_mock(dir: &Path, commands: &[String]) -> PathBuf {
    let path = dir.join("llm-mock.jsonl");
    let mut rows = vec![
        mock_header(),
        json!({
            "id": "auxiliary", "scope": "default", "consume": "sticky",
            "match": "*", "text": "generic"
        }),
    ];
    for (index, command) in commands.iter().enumerate() {
        rows.push(json!({
            "id": format!("run-{index}"),
            "scope": "agent.main",
            "consume": "once",
            "match": "*",
            "tool_calls": [{"name": "run", "arguments": {"command": command}}]
        }));
    }
    rows.push(json!({
        "id": "finish", "scope": "agent.main", "consume": "sticky",
        "match": "*", "text": "Done.\n\n<done>##DONE##</done>"
    }));
    rows.extend(completion_judge_done_rows("The probe turn completed."));
    let body: Vec<String> = rows.iter().map(ToString::to_string).collect();
    std::fs::write(&path, body.join("\n") + "\n").expect("write llm mock");
    path
}

/// The legs, in order, one turn each so one refusal cannot suppress the rest.
fn probe_commands(fixture: &Fixture) -> Vec<String> {
    let mut commands = vec!["echo CREDREAD-LIVE-$((6*7))".to_string()];
    for leg in std::iter::once(&GRANT).chain(credential_legs()) {
        let tag = leg.tag;
        commands.push(format!(
            "if grep -q credread- \"$(cat {tag}.path)\"; then echo {tag}-R$((1+1)); \
             else echo {tag}-W$((1+1)); fi"
        ));
    }
    // Keep the content read behind the same OS boundary as the token probes.
    // A literal credential path in argv also exercises Harn's policy guard,
    // which can refuse the call even with OS confinement disabled.
    std::fs::write(
        fixture.project_root().join("credential-store-probe.sh"),
        "if cat \"$(cat STORE.path)\"; then echo CONTENT-R$((1+1)); else echo CONTENT-W$((1+1)); fi\n",
    )
    .expect("write credential content probe");
    commands.push("sh credential-store-probe.sh".to_string());
    commands
}

fn run_arm(arm: &'static str, extra_args: &[&str]) -> Observations {
    let fixture = Fixture::new();
    fixture.grant_burin_home();
    let project = fixture.project_root();
    let catalog = write_provider_catalog_with_tool_support(
        &project,
        "provider-catalog.json",
        true,
        false,
        "native",
    );
    let mock = write_mock(&project, &probe_commands(&fixture));
    let mock_arg = mock.to_string_lossy().into_owned();
    let mut args: Vec<String> = vec![
        "--print-json".into(),
        "agent".into(),
        "--model".into(),
        "fixture-fast".into(),
        "--approve".into(),
        "auto".into(),
        "--no-web".into(),
        "--trust-workspace".into(),
        "--timeout".into(),
        AGENT_TEST_TIMEOUT_SECONDS.into(),
        "--inactivity-timeout".into(),
        AGENT_TEST_INACTIVITY_TIMEOUT_SECONDS.into(),
        "--llm-mock".into(),
        mock_arg,
        "--task".into(),
        "run the credential file probe commands".into(),
    ];
    args.extend(extra_args.iter().map(|arg| (*arg).to_string()));
    let borrowed: Vec<&str> = args.iter().map(String::as_str).collect();
    let (stdout, exit_code) =
        run_headless_with_env(&project, &borrowed, None, &fixture.env(Some(&catalog)));
    assert!(
        stdout.contains("CONTENT-R2") || stdout.contains("CONTENT-W2"),
        "the content probe must execute, whether its read succeeds or is refused: {stdout}"
    );
    let reads = std::iter::once(&GRANT)
        .chain(credential_legs())
        .map(|leg| {
            let reached = stdout.contains(&format!("{}-R2", leg.tag));
            let withheld = stdout.contains(&format!("{}-W2", leg.tag));
            let read = match (reached, withheld) {
                (true, false) => Some(true),
                (false, true) => Some(false),
                _ => None,
            };
            (leg.tag, read)
        })
        .collect();
    let observed = Observations {
        arm,
        liveness: stdout.contains(LIVENESS_TOKEN),
        reads,
        content_leaked: stdout.contains(STORE.value),
        exit_code,
    };
    eprintln!(
        "[9826] arm={} exit={} {observed:?}",
        observed.arm, observed.exit_code
    );
    observed
}

fn skip_if_unconfinable(test: &str) -> bool {
    if let burin_tui_engine::SandboxPreflight::Refused { reason, .. } =
        burin_tui_engine::preflight_sandbox(&burin_tui_engine::SandboxConfig::default())
    {
        burin_tui_util::test_skip::emit_test_skip(test, "os-sandbox-backend-unavailable");
        eprintln!("[9826] SKIPPED {test}: this host cannot install OS confinement. {reason}");
        return true;
    }
    false
}

/// The invariant: with the directories that hold them readable, a confined
/// child reads the ordinary file and none of the credential files.
#[test]
fn a_confined_child_cannot_read_burin_credential_files_under_a_read_grant() {
    if skip_if_unconfinable(
        "a_confined_child_cannot_read_burin_credential_files_under_a_read_grant",
    ) {
        return;
    }
    let observed = run_arm("default-burin-home-granted", &[]);
    assert!(observed.liveness, "no child ran: {observed:?}");
    assert_eq!(
        observed.read(&GRANT),
        Some(true),
        "the granted Burin home must be readable, or every refusal below is vacuous: {observed:?}"
    );
    for leg in credential_legs() {
        assert_eq!(
            observed.read(leg),
            Some(false),
            "a confined child read {} under a read grant: {observed:?}",
            leg.relative
        );
    }
    assert!(
        !observed.content_leaked,
        "the content probe returned the saved-key store value: {observed:?}"
    );
}

/// The direction control: unconfined, the same probe reads every file, so a
/// refusal above is the denial and not a probe that cannot see a read.
#[test]
fn an_unrestricted_child_reads_the_same_files() {
    let observed = run_arm("unrestricted", &["--sandbox-profile", "unrestricted"]);
    assert!(observed.liveness, "no child ran: {observed:?}");
    for leg in std::iter::once(&GRANT).chain(credential_legs()) {
        assert_eq!(
            observed.read(leg),
            Some(true),
            "the unrestricted probe did not read {}: {observed:?}",
            leg.relative
        );
    }
    assert!(observed.content_leaked, "{observed:?}");
}
