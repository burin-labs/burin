//! Shared local GitHub CLI transport and bounded context text.

use anyhow::{anyhow, Context, Result};

pub(crate) const GH_BINARY_ENV: &str = "BURIN_GH_BINARY";

pub(crate) fn run_gh(project_root: &str, args: &[&str]) -> Result<String> {
    let binary = std::env::var(GH_BINARY_ENV).unwrap_or_else(|_| "gh".to_string());
    let command = std::iter::once(binary.as_str())
        .chain(args.iter().copied())
        .collect::<Vec<_>>()
        .join(" ");
    let mut gh = crate::repo_command::repo_command(&binary);
    crate::project_git::limit_project_git(&mut gh, project_root.as_ref());
    let output = gh
        .args(args)
        .output()
        .with_context(|| format!("run `{command}`"))?;
    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let stdout = String::from_utf8_lossy(&output.stdout);
        let detail = if stderr.trim().is_empty() {
            stdout.trim()
        } else {
            stderr.trim()
        };
        return Err(anyhow!(
            "`{command}` exited with {}: {}",
            output.status,
            truncate_chars(detail, 500)
        ));
    }
    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

pub(crate) fn truncate_bytes(value: &str, max_bytes: usize) -> (String, bool) {
    if value.len() <= max_bytes {
        return (value.to_string(), false);
    }
    let mut end = max_bytes.min(value.len());
    while end > 0 && !value.is_char_boundary(end) {
        end -= 1;
    }
    (value[..end].to_string(), true)
}

pub(crate) fn truncate_chars(value: &str, max_chars: usize) -> String {
    if value.chars().count() <= max_chars {
        return value.to_string();
    }
    let mut out: String = value.chars().take(max_chars).collect();
    out.push_str("...");
    out
}
