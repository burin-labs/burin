//! The operator's per-process git signing override, as a typed session grant.
//!
//! Git reads configuration from the environment as a numbered block:
//! `GIT_CONFIG_COUNT=N` plus `GIT_CONFIG_KEY_i` / `GIT_CONFIG_VALUE_i` for
//! every `i < N`. An operator uses it to make one process sign from a key
//! file (`user.signingkey=~/.ssh/id_ed25519`) without touching any config
//! file. Harn's allowlist does not admit these names, so under a `granted`
//! session they were dropped and the agent's git signed only through the SSH
//! agent, or not at all (bc#9809).
//!
//! The block is admitted as a unit, and only when every pair configures
//! signing. The same mechanism carries `http.extraheader` and other
//! credential-bearing keys, and the agent's children run model-authored
//! commands. Admitting part of a block would mean renumbering it, and then the
//! child's `GIT_CONFIG_KEY_0` would hold a different pair than the launcher's,
//! which every name-based census downstream would misreport. So a block with a
//! single non-signing key is withheld whole, and the run record names that key.

use harn_vm::security::{
    EnvironmentPolicyError, EnvironmentPolicyKind, GrantAudience, GrantSourceSpec, GrantSpec,
    LauncherEnvironment,
};

const COUNT: &str = "GIT_CONFIG_COUNT";

/// Larger than any real signing block and small enough that a corrupt count
/// cannot make preparation enumerate millions of names.
const MAX_PAIRS: usize = 64;

/// Git configuration keys that git's signing path reads to create a signature.
/// Compared lowercased: section and variable names are case-insensitive.
/// Verification-only settings such as `gpg.ssh.allowedSignersFile` are absent
/// on purpose: they are not needed to sign, so a block carrying one is
/// withheld like any other non-signing block.
const SIGNING_KEYS: &[&str] = &[
    "user.signingkey",
    "gpg.format",
    "gpg.program",
    "gpg.openpgp.program",
    "gpg.x509.program",
    "gpg.ssh.program",
    "gpg.ssh.defaultkeycommand",
];

/// Switches that turn signing on. Admitted only when set true: the same key
/// set false would let a commit complete unsigned, which is a bypass rather
/// than a choice of how to sign.
const SIGNING_SWITCHES: &[&str] = &["commit.gpgsign", "tag.gpgsign", "tag.forcesignannotated"];

fn admits(key: &str, value: &str) -> bool {
    let key = key.to_ascii_lowercase();
    if SIGNING_KEYS.contains(&key.as_str()) {
        return true;
    }
    SIGNING_SWITCHES.contains(&key.as_str())
        && matches!(
            value.trim().to_ascii_lowercase().as_str(),
            "true" | "yes" | "on" | "1"
        )
}

/// What became of the launcher's git configuration block. Names only: a key
/// such as `user.signingkey` is git's name for a setting, never its value.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct GitSigningOverride {
    /// The block's keys, in block order, when it was granted to the session.
    pub granted_keys: Vec<String>,
    /// Keys that kept the block out of the session, in block order.
    pub withheld_keys: Vec<String>,
    /// Why the block could not be read at all, when it could not.
    pub unreadable: Option<String>,
}

impl GitSigningOverride {
    /// The run record's account. `path` says how the agent's git will sign:
    /// through the operator's override, or through the user's own git
    /// configuration (which may in turn use an SSH agent).
    pub fn report(&self) -> serde_json::Value {
        let path = if self.granted_keys.is_empty() {
            "git_config"
        } else {
            "process_override"
        };
        serde_json::json!({
            "path": path,
            "override_keys": self.granted_keys,
            "withheld_keys": self.withheld_keys,
            "unreadable": self.unreadable,
        })
    }
}

/// The grants for the launcher's signing override, if it declared one that
/// only configures signing, and the record of what was decided.
pub(super) fn signing_override_grants(
    launcher: &LauncherEnvironment,
) -> Result<(Vec<GrantSpec>, GitSigningOverride), EnvironmentPolicyError> {
    let mut record = GitSigningOverride::default();
    let Some(count) = launcher_value(launcher, COUNT)? else {
        return Ok((Vec::new(), record));
    };
    let pairs = match count.trim().parse::<usize>() {
        Ok(pairs) if pairs <= MAX_PAIRS => pairs,
        _ => {
            record.unreadable = Some(format!("{COUNT} is not a count from 0 to {MAX_PAIRS}"));
            return Ok((Vec::new(), record));
        }
    };
    let mut names = vec![COUNT.to_string()];
    let mut keys = Vec::new();
    for index in 0..pairs {
        let key_name = format!("GIT_CONFIG_KEY_{index}");
        let value_name = format!("GIT_CONFIG_VALUE_{index}");
        let Some(key) = launcher_value(launcher, &key_name)? else {
            // Git refuses a block with a hole in it, so granting the rest
            // would only move the failure into the agent's first git command.
            record.unreadable = Some(format!("{key_name} is unset"));
            return Ok((Vec::new(), record));
        };
        let Some(value) = launcher_value(launcher, &value_name)? else {
            record.unreadable = Some(format!("{value_name} is unset"));
            return Ok((Vec::new(), record));
        };
        let key = key.trim().to_string();
        if !admits(&key, &value) {
            record.withheld_keys.push(recordable_key(&key));
        }
        keys.push(key);
        names.push(key_name);
        names.push(value_name);
    }
    if !record.withheld_keys.is_empty() {
        return Ok((Vec::new(), record));
    }
    record.granted_keys = keys;
    Ok((
        names.iter().map(|name| session_env_grant(name)).collect(),
        record,
    ))
}

/// The names a granted signing block puts in the child, for the prepared run's
/// declared environment, so its intent and authority requirements cover what
/// the session grants.
pub(super) fn signing_override_names(
    launcher: &LauncherEnvironment,
) -> Result<Vec<String>, EnvironmentPolicyError> {
    Ok(signing_override_grants(launcher)?
        .0
        .into_iter()
        .map(|grant| grant.name)
        .collect())
}

/// A withheld key as the run record may name it. A subsection is free text and
/// is often a URL (`url.https://user:token@host/.insteadof`), so only the
/// section and variable names are kept.
fn recordable_key(key: &str) -> String {
    match (key.split_once('.'), key.rsplit_once('.')) {
        (Some((section, _)), Some((_, variable)))
            if section.len() + variable.len() + 1 < key.len() =>
        {
            format!("{section}.<subsection>.{variable}")
        }
        (Some(_), _) => key.to_string(),
        _ => "<not a git configuration key>".to_string(),
    }
}

fn session_env_grant(name: &str) -> GrantSpec {
    GrantSpec {
        name: name.to_string(),
        source: GrantSourceSpec::Env {
            var: name.to_string(),
        },
        expose_as_env: Some(name.to_string()),
        for_command: None,
        expose_to: GrantAudience::Session,
    }
}

/// One launcher value, read through Harn's own resolver so name matching
/// (including Windows casing) has one owner.
fn launcher_value(
    launcher: &LauncherEnvironment,
    name: &str,
) -> Result<Option<String>, EnvironmentPolicyError> {
    let environment = match launcher.launch(
        EnvironmentPolicyKind::Granted,
        vec![session_env_grant(name)],
    ) {
        Ok(environment) => environment,
        Err(EnvironmentPolicyError::MissingEnv { .. }) => return Ok(None),
        Err(error) => return Err(error),
    };
    environment.env_exposure_for(name, &|_, _| None)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn launcher(pairs: &[(&str, &str)]) -> LauncherEnvironment {
        LauncherEnvironment::from_snapshot(
            pairs
                .iter()
                .map(|(name, value)| (name.to_string(), value.to_string()))
                .collect(),
        )
    }

    /// A signing switch set false is a bypass, not a choice of how to sign.
    #[test]
    fn a_switch_that_turns_signing_off_is_withheld() {
        let (grants, record) = signing_override_grants(&launcher(&[
            ("GIT_CONFIG_COUNT", "1"),
            ("GIT_CONFIG_KEY_0", "commit.gpgSign"),
            ("GIT_CONFIG_VALUE_0", "false"),
        ]))
        .unwrap();
        assert!(grants.is_empty());
        assert_eq!(record.withheld_keys, vec!["commit.gpgSign"]);
    }

    /// A verification-only setting is not needed to sign, so it withholds the
    /// block like any other non-signing key.
    #[test]
    fn a_verification_only_setting_withholds_the_block() {
        let (grants, record) = signing_override_grants(&launcher(&[
            ("GIT_CONFIG_COUNT", "2"),
            ("GIT_CONFIG_KEY_0", "user.signingkey"),
            ("GIT_CONFIG_VALUE_0", "/key"),
            ("GIT_CONFIG_KEY_1", "gpg.ssh.allowedSignersFile"),
            ("GIT_CONFIG_VALUE_1", "/allowed"),
        ]))
        .unwrap();
        assert!(grants.is_empty());
        assert_eq!(
            record.withheld_keys,
            vec!["gpg.<subsection>.allowedSignersFile"]
        );
    }

    /// The product-path test covers granted and withheld blocks. This is the
    /// malformed case it does not reach. Git refuses a block with a missing pair; granting the rest would only
    /// move that failure into the agent's first git command.
    #[test]
    fn a_block_with_a_hole_is_reported_unreadable() {
        let (grants, record) = signing_override_grants(&launcher(&[
            ("GIT_CONFIG_COUNT", "2"),
            ("GIT_CONFIG_KEY_0", "gpg.format"),
            ("GIT_CONFIG_VALUE_0", "ssh"),
        ]))
        .unwrap();
        assert!(grants.is_empty());
        assert_eq!(
            record.unreadable.as_deref(),
            Some("GIT_CONFIG_KEY_1 is unset")
        );
    }
}
