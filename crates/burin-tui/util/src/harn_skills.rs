//! Shared `/harn-skills` command helper.
//!
//! The canonical Harn skill corpus lives in the bundled `harn` binary. This
//! helper keeps the TUI command as a thin browser over `harn skill list/get`
//! instead of vendoring skill metadata into Burin.

use anyhow::{anyhow, Result};
use serde_json::Value;

use crate::harn_driver;

pub fn run_command(project_root: &str, args: &[String]) -> Result<String> {
    match args.first().map(String::as_str) {
        None | Some("list" | "ls") => {
            let payload = harn_driver::run_native(
                project_root,
                &["skill".to_string(), "list".to_string()],
                true,
            )?;
            Ok(render_list(&payload))
        }
        Some("get" | "show" | "inspect") => {
            let name = required_skill_name(args)?;
            run_get(project_root, name)
        }
        Some(name) if !name.starts_with('-') && args.len() == 1 => run_get(project_root, name),
        _ => Err(anyhow!(usage())),
    }
}

pub fn usage() -> String {
    "Usage: /harn-skills [list|get <name>]".to_string()
}

pub fn render_list(payload: &Value) -> String {
    let skills = payload
        .get("skills")
        .and_then(Value::as_array)
        .cloned()
        .unwrap_or_default();
    let mut lines = vec![format!("Harn skills: {} canonical skill(s).", skills.len())];
    for skill in skills {
        let Some(name) = skill.get("name").and_then(Value::as_str) else {
            continue;
        };
        let short = skill
            .get("short")
            .or_else(|| skill.get("description"))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|value| !value.is_empty())
            .unwrap_or("No summary.");
        lines.push(format!("- {name}: {short}"));
    }
    lines.push("Run `/harn-skills get <name>` to show the full SKILL.md.".to_string());
    lines.join("\n")
}

pub fn render_get(payload: &Value, requested_name: &str) -> String {
    let name = payload
        .get("name")
        .and_then(Value::as_str)
        .filter(|value| !value.trim().is_empty())
        .unwrap_or(requested_name);
    let short = payload
        .get("short")
        .or_else(|| payload.get("description"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty());
    let when_to_use = payload
        .get("when_to_use")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty());
    let body = payload
        .get("body")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|value| !value.is_empty());

    let mut lines = vec![format!("Harn skill: {name}")];
    if let Some(short) = short {
        lines.push(short.to_string());
    }
    if let Some(when_to_use) = when_to_use {
        lines.push(format!("Use when: {when_to_use}"));
    }
    if let Some(body) = body {
        lines.push(String::new());
        lines.push(body.to_string());
    }
    lines.join("\n")
}

fn required_skill_name(args: &[String]) -> Result<&str> {
    match args {
        [_, name] if !name.trim().is_empty() && !name.starts_with('-') => Ok(name),
        _ => Err(anyhow!("Usage: /harn-skills get <name>")),
    }
}

fn run_get(project_root: &str, name: &str) -> Result<String> {
    let payload = harn_driver::run_native(
        project_root,
        &[
            "skill".to_string(),
            "get".to_string(),
            name.to_string(),
            "--full".to_string(),
        ],
        true,
    )?;
    Ok(render_get(&payload, name))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn render_list_summarizes_canonical_skills() {
        let payload = json!({
            "skills": [
                {"name": "harn-language", "short": "Language syntax."},
                {"name": "harn-testing", "description": "Fixture authoring."}
            ]
        });
        let notice = render_list(&payload);
        assert!(notice.contains("Harn skills: 2 canonical skill(s)."));
        assert!(notice.contains("- harn-language: Language syntax."));
        assert!(notice.contains("- harn-testing: Fixture authoring."));
        assert!(notice.contains("/harn-skills get <name>"));
    }

    #[test]
    fn render_get_includes_body_when_present() {
        let payload = json!({
            "name": "harn-language",
            "short": "Language syntax.",
            "when_to_use": "Use for Harn code.",
            "body": "# Harn language\n\nDetails."
        });
        let notice = render_get(&payload, "harn-language");
        assert!(notice.contains("Harn skill: harn-language"));
        assert!(notice.contains("Use when: Use for Harn code."));
        assert!(notice.contains("# Harn language"));
    }

    #[cfg(unix)]
    #[test]
    fn run_command_invokes_harn_skill_cli() {
        let dir = tempfile::TempDir::new().expect("temp dir");
        let _guard = crate::test_env::EnvGuard::new(&["BURIN_HARN_BINARY", "HARN_BINARY"]);
        let fake = dir.path().join("skill");
        let capture = dir.path().join("args.txt");
        crate::test_exec::publish_shell_stub(
            &fake,
            &format!(
                "echo \"skill $@\" >> {}\n\
                 if [ \"$1\" = \"list\" ]; then\n\
                   printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"skills\":[{{\"name\":\"harn-language\",\"short\":\"Language syntax.\"}}]}}}}'\n\
                   exit 0\n\
                 fi\n\
                 if [ \"$1\" = \"get\" ]; then\n\
                   printf '%s\\n' '{{\"schemaVersion\":1,\"ok\":true,\"data\":{{\"name\":\"harn-language\",\"short\":\"Language syntax.\",\"when_to_use\":\"Use for Harn code.\",\"body\":\"# Harn language\"}}}}'\n\
                   exit 0\n\
                 fi\n\
                 echo 'bad command' >&2\n\
                 exit 7\n",
                capture.display()
            ),
        );
        std::env::set_var("BURIN_HARN_BINARY", "/bin/sh");
        let root = dir.path().to_str().expect("utf8");

        let list = run_command(root, &[]).expect("list");
        assert!(list.contains("harn-language"));
        let get =
            run_command(root, &["get".to_string(), "harn-language".to_string()]).expect("get");
        assert!(get.contains("# Harn language"));

        let captured = std::fs::read_to_string(capture).expect("captured args");
        assert!(captured.contains("skill list --json"));
        assert!(captured.contains("skill get harn-language --full --json"));
    }
}
