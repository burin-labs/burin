//! Whether the person has let Burin hand their GitHub CLI login to `gh`.
//!
//! No answer means no: an unset or unreadable choice never reaches the login.

use serde::{Deserialize, Serialize};

use crate::config_file;

const CONFIG_FILE: &str = "config.json";
const CONFIG_KEY: &str = "githubCliLogin";

#[derive(Clone, Copy, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum GithubCliLoginDecision {
    Allowed,
    Declined,
}

#[derive(Default, Deserialize, Serialize)]
struct GithubCliLoginConfig {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    decision: Option<GithubCliLoginDecision>,
}

/// The saved answer, or `None` when the question has not been answered.
pub fn load() -> Option<GithubCliLoginDecision> {
    let path = crate::paths::burin_home()?.join(CONFIG_FILE);
    config_file::read_subtree::<GithubCliLoginConfig>(&path, &[CONFIG_KEY])
        .ok()
        .flatten()?
        .decision
}

/// Save the answer, leaving every other setting in the document alone.
pub fn save(decision: GithubCliLoginDecision) -> Result<(), config_file::ConfigFileError> {
    let path = crate::paths::burin_home()
        .map(|home| home.join(CONFIG_FILE))
        .ok_or_else(|| config_file::missing_path_error("no Burin home directory"))?;
    config_file::update_subtree::<GithubCliLoginConfig>(&path, &[CONFIG_KEY], |config| {
        config.decision = Some(decision);
    })?;
    Ok(())
}
