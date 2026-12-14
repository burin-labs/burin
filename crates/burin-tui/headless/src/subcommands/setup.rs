//! `setup [--scan-only]` — record the repository's declared checks and
//! conventions through the shared Harn environment profile, so every agent
//! session on the project starts with them. Both forms are the same
//! deterministic scan on this surface; the TUI's `/scan` and the macOS app's
//! project scan record the same profile.

use anyhow::{anyhow, Result};
use serde_json::Value;

pub fn run_setup(project_root: &str) -> Result<Value> {
    burin_tui_util::env_profile_commands::record_repo_setup(std::path::Path::new(project_root))
        .map_err(|error| anyhow!(error))
}
