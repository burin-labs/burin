//! The one constructor for a child that runs repository-supplied code.
//!
//! Burin starts some children itself, outside any Harn session: a project's
//! lifecycle setup commands, its language servers, its `pnpm` scripts, the
//! PR monitor's setup and verification commands, and Harn scripts that live in
//! the project. Each of them used to inherit Burin's whole environment, which
//! may hold the user's raw provider keys (`OPENAI_API_KEY` and the rest), so
//! any of that code could read them (bc#9611).
//!
//! [`repo_command`] builds the command with provider and account credentials removed
//! from what it inherits. Provider names come from Harn's packaged
//! catalog plus Burin's overlay, so a provider added to the catalog is withheld
//! without anyone editing a list here. A child that genuinely needs a key names
//! it in its own explicit `env`, which still wins because it is applied after
//! the removal.
//! Secret-provider payload variables are also withheld. Its public chain and
//! namespace configuration remain available. Git queries use this boundary too:
//! a program resolved through PATH can be repository-supplied code.
//!
//! Children that run Harn itself on Burin's behalf (title generation, workflow
//! and connector runs) are nested model callers and keep their credentials:
//! Harn holds them in-process and withholds them from its own children. That
//! holds only for a `harn` Burin trusts. A binary the project supplied is the
//! project's code, so [`harn_command`] starts it like any other project child
//! (bc#9934). The spawn audit in `tests/repo_spawn_audit.rs` names every other
//! raw spawn and why it may bypass this module.

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsStr;
use std::process::Command;
use std::sync::OnceLock;

use harn_provider_catalog::config::{
    auth_env_names, embedded_config, parse_config_toml, ProvidersConfig,
};

/// Burin's provider overlay, the input the vendored catalog is generated from
/// together with Harn's packaged providers. Compiled in so a project's own
/// catalog file cannot narrow what is withheld.
const BURIN_PROVIDERS_OVERLAY: &str =
    include_str!("../../../../Sources/BurinCore/Resources/providers.toml");

fn product_providers() -> ProvidersConfig {
    let overlay = parse_config_toml(BURIN_PROVIDERS_OVERLAY)
        .expect("Burin's providers.toml overlay must parse");
    embedded_config(Some(&overlay))
}

/// Every environment name a catalogued provider declares as its credential.
pub fn provider_credential_env_names() -> &'static BTreeSet<String> {
    static NAMES: OnceLock<BTreeSet<String>> = OnceLock::new();
    NAMES.get_or_init(|| {
        product_providers()
            .providers
            .values()
            .flat_map(|provider| {
                auth_env_names(&provider.auth_env)
                    .into_iter()
                    .chain(provider.credential_env.iter().cloned())
            })
            .collect()
    })
}

/// An environment name as the platform compares it. Windows names are
/// case-insensitive, so `openai_api_key` is the same variable as
/// `OPENAI_API_KEY` there; Unix names are case-sensitive. Every name this
/// module declares is uppercase.
fn platform_env_name(name: &str) -> std::borrow::Cow<'_, str> {
    if cfg!(windows) {
        std::borrow::Cow::Owned(name.to_ascii_uppercase())
    } else {
        std::borrow::Cow::Borrowed(name)
    }
}

/// Whether `name` is a provider credential no repository child may inherit.
pub fn is_provider_credential(name: &str) -> bool {
    provider_credential_env_names().contains(platform_env_name(name).as_ref())
}

const SECRET_PAYLOAD_PREFIX: &str = "HARN_SECRET_";
const PUBLIC_SECRET_ENV_NAMES: [&str; 2] = ["HARN_SECRET_PROVIDERS", "HARN_SECRET_NAMESPACE"];

/// Secret-provider configuration is public; its payload variables are not.
/// Shared with engine startup so staging and child admission use one rule.
pub fn is_secret_payload_env(name: &str) -> bool {
    let name = platform_env_name(name);
    name.starts_with(SECRET_PAYLOAD_PREFIX) && !PUBLIC_SECRET_ENV_NAMES.contains(&name.as_ref())
}

fn is_host_credential(name: &str) -> bool {
    is_provider_credential(name) || is_secret_payload_env(name)
}

fn inherited_credential_env_names() -> BTreeSet<String> {
    let mut names = provider_credential_env_names().clone();
    names.extend(std::env::vars_os().filter_map(|(name, _)| {
        name.into_string()
            .ok()
            .filter(|name| is_secret_payload_env(name))
    }));
    names
}

/// A command for repository-supplied code: it inherits Burin's environment
/// except host credentials. Explicit `env` entries set afterwards win.
pub fn repo_command(program: impl AsRef<OsStr>) -> Command {
    let mut command = Command::new(program);
    for name in inherited_credential_env_names() {
        command.env_remove(name);
    }
    command
}

/// A command for a discovered `harn` binary. A trusted binary inherits
/// Burin's environment, provider credentials included, because it calls
/// models; a project-supplied one is built by [`repo_command`]. Callers reach
/// this through `harn_driver::HarnBinary::command`.
pub(crate) fn harn_command(binary: &std::path::Path, receives_credentials: bool) -> Command {
    if receives_credentials {
        Command::new(binary)
    } else {
        repo_command(binary)
    }
}

/// A POSIX login shell running `script` as repository-supplied code.
///
/// A login shell reads the person's profile files, which may export a provider
/// key after [`repo_command`] removed the inherited one. The shell therefore
/// unsets every provider and account credential, plus secret payloads introduced
/// by the profile, once its startup files have run, then
/// evaluates `script`, which arrives as a positional argument and is never
/// spliced into the shell text.
#[cfg(unix)]
pub fn repo_login_shell(script: &str) -> Command {
    let credential_names = inherited_credential_env_names();
    let names: Vec<&str> = credential_names
        .iter()
        .map(String::as_str)
        .filter(|name| is_shell_identifier(name))
        .collect();
    let mut command = repo_command("/bin/sh");
    command.args([
        "-lc",
        &format!(
            r#"unset {} || exit 125
# Inspect exported names after profile startup. Values are never evaluated.
# POSIX sh uses 'export'; bash may use 'declare -x'. Read runs in this shell
# so removals affect the repository command, not a pipeline subshell.
while IFS= read -r __burin_export; do
  case "$__burin_export" in
    "export "{prefix}* | "declare -x "{prefix}*)
      __burin_name=${{__burin_export#export }}
      __burin_name=${{__burin_name#declare -x }}
      __burin_name=${{__burin_name%%=*}}
      # Multiline values can resemble export records. Only identifiers qualify.
      case "$__burin_name" in *[!A-Za-z0-9_]*) continue ;; esac
      case "$__burin_name" in
        {public_names}) ;;
        {prefix}*) unset "$__burin_name" || exit 125 ;;
      esac
      ;;
  esac
done <<__BURIN_EXPORTED_ENV
$(export -p)
__BURIN_EXPORTED_ENV
unset __burin_export __burin_name
eval "$1""#,
            names.join(" "),
            prefix = SECRET_PAYLOAD_PREFIX,
            public_names = PUBLIC_SECRET_ENV_NAMES.join("|"),
        ),
        "burin-repo-shell",
        script,
    ]);
    command
}

#[cfg(unix)]
fn is_shell_identifier(name: &str) -> bool {
    let mut chars = name.chars();
    chars
        .next()
        .is_some_and(|first| first == '_' || first.is_ascii_alphabetic())
        && chars.all(|c| c == '_' || c.is_ascii_alphanumeric())
}

/// Drop host credentials from an environment map a caller builds from
/// Burin's own environment before handing it to a [`repo_command`].
pub fn withhold_host_credentials(env: &mut BTreeMap<String, String>) {
    env.retain(|name, _| !is_host_credential(name));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_product_catalog_names_the_common_provider_credentials() {
        let names = provider_credential_env_names();
        for name in ["OPENAI_API_KEY", "ANTHROPIC_API_KEY", "GEMINI_API_KEY"] {
            assert!(names.contains(name), "catalog no longer declares {name}");
        }
        assert!(!names.contains("PATH"));
        assert!(names.iter().all(|name| name == &name.to_ascii_uppercase()));
    }

    /// The IDE withholds by the vendored JSON catalog; the TUI by its inputs,
    /// Harn's packaged catalog plus Burin's overlay. Drift would leak a key.
    #[test]
    fn the_vendored_ide_catalog_withholds_the_same_credentials() {
        let vendored = crate::model_catalog::ProviderCatalog::from_json_str(include_str!(
            "../../../../Sources/BurinCore/Resources/provider-catalog/provider-catalog.json"
        ))
        .unwrap();
        assert_eq!(
            &crate::provider_env::catalog_credential_env_keys(&vendored),
            provider_credential_env_names()
        );
    }

    /// Windows treats a mixed-case name as the same variable, so it is the same
    /// credential there; Unix keeps it distinct. Public configuration stays
    /// public in either spelling.
    #[test]
    fn credential_names_follow_platform_case_rules() {
        let mut env = BTreeMap::from([
            ("openai_api_key".to_owned(), "provider".to_owned()),
            (
                "harn_secret_burin_provider_auth_openai_api_key".to_owned(),
                "payload".to_owned(),
            ),
            ("harn_secret_providers".to_owned(), "env,keyring".to_owned()),
            ("OPENAI_API_KEY".to_owned(), "provider".to_owned()),
            ("HARN_SECRET_NAMESPACE".to_owned(), "burin".to_owned()),
            ("PATH".to_owned(), "/bin".to_owned()),
        ]);
        withhold_host_credentials(&mut env);
        let kept: Vec<&str> = env.keys().map(String::as_str).collect();
        if cfg!(windows) {
            assert_eq!(
                kept,
                ["HARN_SECRET_NAMESPACE", "PATH", "harn_secret_providers"]
            );
        } else {
            assert_eq!(
                kept,
                [
                    "HARN_SECRET_NAMESPACE",
                    "PATH",
                    "harn_secret_burin_provider_auth_openai_api_key",
                    "harn_secret_providers",
                    "openai_api_key",
                ]
            );
        }
        assert_eq!(
            is_secret_payload_env("Harn_Secret_Burin_Provider_Auth_X"),
            cfg!(windows)
        );
        assert!(!is_secret_payload_env("Harn_Secret_Providers"));
    }

    #[cfg(unix)]
    #[test]
    fn sdk_inputs_stay_with_trusted_harn_and_out_of_repository_children() {
        let names: BTreeSet<String> = product_providers()
            .providers
            .values()
            .flat_map(|provider| provider.credential_env.iter().cloned())
            .collect();
        assert!(
            !names.is_empty(),
            "the released catalog must reach SDK credential inputs"
        );
        let keys: Vec<&str> = names.iter().map(String::as_str).collect();
        let guard = crate::test_env::EnvGuard::new(&keys);
        for key in &keys {
            guard.set(key, "fixture-sdk-input-must-not-be-printed");
        }
        let report = |command: &mut Command| {
            let output = command.args([
                "-c",
                "for name do if printenv \"$name\" >/dev/null; then printf '%s\\n' \"$name\"; fi; done",
                "sdk-input-probe",
            ]).args(&keys).output().expect("run SDK input probe");
            assert!(output.status.success(), "SDK input probe must execute");
            assert!(
                output.stderr.is_empty(),
                "SDK input probe must not fail silently"
            );
            String::from_utf8(output.stdout).unwrap()
        };
        let expected = keys.join("\n") + "\n";
        assert_eq!(
            report(&mut harn_command(std::path::Path::new("sh"), true)),
            expected
        );
        assert_eq!(report(&mut repo_command("sh")), "");
        assert_eq!(
            report(repo_command("sh").env(keys[0], "fixture-explicit-sdk-input")),
            format!("{}\n", keys[0]),
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_repo_child_loses_inherited_credentials_but_keeps_explicit_ones() {
        let guard = crate::test_env::EnvGuard::new(&[
            "OPENAI_API_KEY",
            "BURIN_9611_PROBE",
            "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
            "HARN_SECRET_PROVIDERS",
            "HARN_SECRET_NAMESPACE",
        ]);
        guard.set("OPENAI_API_KEY", "sk-dummy-canary");
        guard.set("BURIN_9611_PROBE", "kept");
        guard.set(
            "HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY",
            "synthetic-payload",
        );
        guard.set("HARN_SECRET_PROVIDERS", "env");
        guard.set("HARN_SECRET_NAMESPACE", "fixture");
        let report = |command: &mut Command| {
            let output = command
                .args([
                    "-c",
                    "echo ${OPENAI_API_KEY:-ABSENT}/${HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY:-ABSENT}/${BURIN_9611_PROBE:-ABSENT}/${HARN_SECRET_PROVIDERS:-ABSENT}/${HARN_SECRET_NAMESPACE:-ABSENT}",
                ])
                .output()
                .expect("run sh");
            String::from_utf8(output.stdout).unwrap().trim().to_string()
        };
        // Control: a raw command hands the child the key.
        assert_eq!(
            report(&mut Command::new("sh")),
            "sk-dummy-canary/synthetic-payload/kept/env/fixture"
        );
        assert_eq!(
            report(&mut repo_command("sh")),
            "ABSENT/ABSENT/kept/env/fixture"
        );
        assert_eq!(
            report(repo_command("sh").env("OPENAI_API_KEY", "declared")),
            "declared/ABSENT/kept/env/fixture"
        );
        // Lifecycle callers reconstruct the environment after Command's removals.
        let mut reconstructed = std::env::vars().collect();
        withhold_host_credentials(&mut reconstructed);
        assert_eq!(
            report(repo_command("sh").envs(reconstructed)),
            "ABSENT/ABSENT/kept/env/fixture"
        );
    }

    /// A login profile that exports a key must not hand it back to the script.
    #[cfg(unix)]
    #[test]
    fn a_repo_login_shell_unsets_credentials_its_profile_exports() {
        let _guard =
            crate::test_env::EnvGuard::new(&["HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY"]);
        let home = tempfile::tempdir().expect("home");
        std::fs::write(
            home.path().join(".profile"),
            "export OPENAI_API_KEY=from-login-profile\nexport HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY=synthetic-profile-payload\nexport HARN_SECRET_BURIN_PROFILE_MULTILINE='first\nexport HARN_SECRET_BAD NAME=synthetic-hidden\nlast'\nexport HARN_SECRET_PROVIDERS=env\nexport HARN_SECRET_NAMESPACE=fixture\nexport BURIN_9611_PROFILE=kept\n",
        )
        .expect("profile");
        let script = "echo ${OPENAI_API_KEY:-ABSENT}/${HARN_SECRET_BURIN_PROVIDER_AUTH_OPENAI_API_KEY:-ABSENT}/${BURIN_9611_PROFILE:-ABSENT}/${HARN_SECRET_PROVIDERS:-ABSENT}/${HARN_SECRET_NAMESPACE:-ABSENT}";
        let report = |mut command: Command| {
            let output = command
                .env("HOME", home.path())
                .env("ENV", "")
                .output()
                .expect("run sh");
            String::from_utf8(output.stdout).unwrap().trim().to_string()
        };
        // Control: a plain login shell reads the key back from the profile.
        let mut control = Command::new("/bin/sh");
        control.args(["-lc", script]);
        assert_eq!(
            report(control),
            "from-login-profile/synthetic-profile-payload/kept/env/fixture"
        );
        assert_eq!(
            report(repo_login_shell(script)),
            "ABSENT/ABSENT/kept/env/fixture"
        );
    }

    #[cfg(unix)]
    #[test]
    fn a_profile_payload_that_cannot_be_removed_blocks_repository_execution() {
        let _guard = crate::test_env::EnvGuard::new(&["HARN_SECRET_BURIN_PROFILE_PROBE"]);
        let home = tempfile::tempdir().expect("home");
        let reached = home.path().join("repository-command");
        std::fs::write(
            home.path().join(".profile"),
            "HARN_SECRET_BURIN_PROFILE_PROBE=synthetic-profile-payload\nreadonly HARN_SECRET_BURIN_PROFILE_PROBE\nexport HARN_SECRET_BURIN_PROFILE_PROBE\n",
        ).expect("profile");
        let result = repo_login_shell("printf reached > \"$BURIN_PROFILE_REACHED\"")
            .env("HOME", home.path())
            .env("ENV", "")
            .env("BURIN_PROFILE_REACHED", &reached)
            .output()
            .expect("run sh");
        assert!(!result.status.success());
        assert!(
            !reached.exists(),
            "repository code must not run with an unremovable secret"
        );
    }
}
