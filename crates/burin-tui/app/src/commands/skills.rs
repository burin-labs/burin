use std::{
    fs::{self, OpenOptions},
    io::{self, Write},
    path::{Path, PathBuf},
};

use burin_tui_host::HostSessionControls;
use burin_tui_state::ActiveSkillSnapshot;

use crate::core::{skill_catalog, SkillCatalog, SkillCatalogEntry};

use super::skills_dogfood::parse_skills_dogfood_options;

const SKILL_USAGE: &str = "Usage: /skill [list|show <id-or-name>|run <id-or-name> [args...]|create <name>]\n\
/skill run resolves the shared SKILL.md catalog and submits the skill body as the next prompt turn. $ARGUMENTS and $1..$n placeholders expand from [args...].\n\
/skill create scaffolds <project>/.agents/skills/<name>/SKILL.md for cross-agent reuse.";
const SKILL_RUN_USAGE: &str = "Usage: /skill run <id-or-name> [args...]";
const SKILL_CREATE_USAGE: &str = "Usage: /skill create <name>";
pub(super) const SKILLS_USAGE: &str = "Usage: /skills [status|active|on|off|explain [--task <text>|<text>]|dogfood [--headless-probe] [--live-headless --model <id>] [--headless-binary <path>] [--fixture <id>] [--skill <name>] [--repeat <n>] [--timeout-seconds <n>]]";

pub(crate) enum SkillCommandOutput {
    Notice(String),
    Prompt { notice: String, prompt: String },
}

pub(crate) fn run_skills_command(
    controls: &HostSessionControls,
    project_root: &str,
    active_skills: &[ActiveSkillSnapshot],
    args: &[String],
) -> Result<String, String> {
    let subcommand = args.first().map(String::as_str).unwrap_or("status");
    match normalize_toggle_arg(subcommand).as_str() {
        "status" | "" => {
            if args.len() > 1 {
                return Ok(burin_tui_util::localization::translate(SKILLS_USAGE).to_string());
            }
            Ok(skills_status(
                controls.project_skills_enabled(),
                &skill_catalog(project_root),
            ))
        }
        "active" | "runtime" | "current" => {
            if args.len() > 1 {
                return Ok(burin_tui_util::localization::translate(SKILLS_USAGE).to_string());
            }
            Ok(skills_active_status(active_skills))
        }
        "on" => {
            if args.len() > 1 {
                return Ok(burin_tui_util::localization::translate(SKILLS_USAGE).to_string());
            }
            controls.set_project_skills_enabled(true);
            Ok(skills_status(true, &skill_catalog(project_root)))
        }
        "off" => {
            if args.len() > 1 {
                return Ok(burin_tui_util::localization::translate(SKILLS_USAGE).to_string());
            }
            controls.set_project_skills_enabled(false);
            Ok(skills_status(false, &skill_catalog(project_root)))
        }
        "explain" | "why" | "diagnose" | "doctor" => {
            let task_text = parse_skills_explain_task(args)?;
            burin_tui_util::skill_activation::explain(
                project_root,
                controls.project_skills_enabled(),
                task_text.as_deref(),
            )
            .map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to explain skill activation: {error}",
                    error = error
                )
            })
        }
        "dogfood" | "audit" | "test" => {
            let options = parse_skills_dogfood_options(args)?;
            burin_tui_util::skill_activation::dogfood(project_root, &options).map_err(|error| {
                burin_tui_util::localized_format!(
                    "failed to run skill dogfood: {error}",
                    error = error
                )
            })
        }
        "help" => {
            if args.len() > 1 {
                return Ok(burin_tui_util::localization::translate(SKILLS_USAGE).to_string());
            }
            Ok(burin_tui_util::localization::translate(SKILLS_USAGE).to_string())
        }
        _ => Ok(burin_tui_util::localization::translate(SKILLS_USAGE).to_string()),
    }
}

fn parse_skills_explain_task(args: &[String]) -> Result<Option<String>, String> {
    match args.get(1).map(String::as_str) {
        None => Ok(None),
        Some("--task" | "-t") => {
            let task = args[2..].join(" ");
            if task.trim().is_empty() {
                return Err(burin_tui_util::localization::translate(SKILLS_USAGE).to_string());
            }
            Ok(Some(task))
        }
        Some(_) => {
            let task = args[1..].join(" ");
            let task = task.trim();
            if task.is_empty() {
                Ok(None)
            } else {
                Ok(Some(task.to_string()))
            }
        }
    }
}

pub(crate) fn run_skill_command(
    project_root: &str,
    args: &[String],
    session_id: Option<&str>,
) -> Result<SkillCommandOutput, String> {
    let subcommand = args.first().map(String::as_str).unwrap_or("list");
    match subcommand {
        "list" | "ls" => Ok(SkillCommandOutput::Notice(format_skill_list(
            &skill_catalog(project_root),
        ))),
        "show" | "cat" | "inspect" => {
            let target = args.get(1).ok_or_else(|| {
                burin_tui_util::localization::translate("Usage: /skill show <id-or-name>")
                    .to_string()
            })?;
            let catalog = skill_catalog(project_root);
            let entry = resolve_skill(&catalog, target)?;
            Ok(SkillCommandOutput::Notice(format_skill_show(entry)?))
        }
        "run" => {
            let target = args.get(1).ok_or_else(|| {
                burin_tui_util::localization::translate(SKILL_RUN_USAGE).to_string()
            })?;
            let catalog = skill_catalog(project_root);
            let entry = resolve_skill_for_usage(
                &catalog,
                target,
                burin_tui_util::localization::translate(SKILL_RUN_USAGE),
            )?;
            if !entry.user_invocable {
                return Err(burin_tui_util::localized_format!(
                    "Skill `{}` is not marked user-invocable.",
                    entry.id
                ));
            }
            let prompt = format_skill_run_prompt(entry, &args[2..], session_id);
            Ok(SkillCommandOutput::Prompt {
                notice: burin_tui_util::localized_format!("Submitted skill `{}`.", entry.id),
                prompt,
            })
        }
        "create" => {
            if args.len() != 2 {
                return Err(burin_tui_util::localization::translate(SKILL_CREATE_USAGE).to_string());
            }
            let path = scaffold_project_skill(project_root, &args[1])?;
            Ok(SkillCommandOutput::Notice(
                burin_tui_util::localized_format!("Created skill scaffold at {}", path.display()),
            ))
        }
        "help" | "-h" | "--help" => Ok(SkillCommandOutput::Notice(
            burin_tui_util::localization::translate(SKILL_USAGE).to_string(),
        )),
        _ => Ok(SkillCommandOutput::Notice(
            burin_tui_util::localization::translate(SKILL_USAGE).to_string(),
        )),
    }
}

fn normalize_toggle_arg(raw: &str) -> String {
    match raw.trim().to_ascii_lowercase().as_str() {
        "enable" | "enabled" | "true" => "on".to_string(),
        "disable" | "disabled" | "false" => "off".to_string(),
        "-h" | "--help" => "help".to_string(),
        other => other.to_string(),
    }
}

fn skills_status(enabled: bool, catalog: &SkillCatalog) -> String {
    let toggle_hint = if enabled {
        burin_tui_util::localization::translate(
            "Use /skills off to omit project/user SKILL.md entries from future turns.",
        )
    } else {
        burin_tui_util::localization::translate(
            "Use /skills on to include project/user SKILL.md entries again.",
        )
    };
    let root_summary =
        catalog
            .summary
            .as_deref()
            .unwrap_or(burin_tui_util::localization::translate(
                "No active skill roots.",
            ));
    burin_tui_util::localized_format!("Project/user SKILL.md catalog injection is {}. {} resolved skill(s). {} Bundled language and environment cards still follow project signals. Use /skills explain to see the active cards; /skill list or /skill-catalog inspect the catalog; /skill run <id-or-name> invokes one explicitly. {}",
        super::util::enabled_word(enabled),
        catalog.total,
        root_summary,
        toggle_hint)
}

fn skills_active_status(active_skills: &[ActiveSkillSnapshot]) -> String {
    if active_skills.is_empty() {
        return burin_tui_util::localization::translate("No runtime skills are active. Use /skills explain <task> to preview which cards the next turn would receive.").to_string();
    }

    let mut lines = vec![burin_tui_util::localized_format!(
        "Active runtime skills: {}.",
        active_skills.len()
    )];
    lines.push(
        burin_tui_util::localization::translate(
            "These are receipts from Harn session updates, not a fresh activation prediction.",
        )
        .to_string(),
    );
    lines.push(String::new());
    for skill in active_skills {
        lines.push(format!(
            "- {}{}",
            skill.name,
            if skill.iteration > 0 {
                format!(" (iteration {})", skill.iteration)
            } else {
                String::new()
            }
        ));
        if let Some(reason) = skill
            .reason
            .as_deref()
            .map(str::trim)
            .filter(|reason| !reason.is_empty())
        {
            lines.push(burin_tui_util::localized_format!(
                "  Reason: {reason}",
                reason = reason
            ));
        }
        if !skill.allowed_tools.is_empty() {
            lines.push(burin_tui_util::localized_format!(
                "  Scoped tools: {}",
                skill.allowed_tools.join(", ")
            ));
        }
    }
    lines.join("\n")
}

fn format_skill_list(catalog: &SkillCatalog) -> String {
    if catalog.total == 0 {
        return catalog.empty_message.clone();
    }

    let mut lines = Vec::new();
    lines.push(burin_tui_util::localized_format!(
        "Skills: {} resolved.",
        catalog.total
    ));
    if let Some(summary) = &catalog.summary {
        lines.push(summary.clone());
    }
    lines.push(
        burin_tui_util::localization::translate("Use /skill show <id-or-name> to inspect, /skill run <id-or-name> [args...] to invoke, or /skill create <name> to scaffold.")
            .to_string(),
    );
    lines.push(String::new());
    for entry in &catalog.entries {
        let labels = skill_metadata_labels(entry);
        let suffix = if labels.is_empty() {
            String::new()
        } else {
            format!(" [{}]", labels.join(", "))
        };
        lines.push(format!(
            "- {}{}: {}",
            entry.id,
            suffix,
            if entry.summary.is_empty() {
                burin_tui_util::localization::translate("No summary in SKILL.md.")
            } else {
                entry.summary.as_str()
            }
        ));
    }
    lines.join("\n")
}

fn format_skill_show(entry: &SkillCatalogEntry) -> Result<String, String> {
    let body = fs::read_to_string(&entry.skill_file).map_err(|error| {
        burin_tui_util::localized_format!("Failed to read {}: {error}", entry.id, error = error)
    })?;
    let mut lines = Vec::new();
    lines.push(burin_tui_util::localized_format!("Skill: {}", entry.id));
    lines.push(burin_tui_util::localized_format!(
        "Source: {}",
        entry.source
    ));
    lines.push(burin_tui_util::localized_format!(
        "Path: {}",
        entry.skill_file.display()
    ));
    if !entry.summary.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "Summary: {}",
            entry.summary
        ));
    }
    if let Some(license) = &entry.license {
        lines.push(burin_tui_util::localized_format!(
            "License: {license}",
            license = license
        ));
    }
    if !entry.compatibility.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "Compatibility: {}",
            entry.compatibility.join(", ")
        ));
    }
    if let Some(when_to_use) = &entry.when_to_use {
        lines.push(burin_tui_util::localized_format!(
            "When to use: {when_to_use}",
            when_to_use = when_to_use
        ));
    }
    if !entry.allowed_tools.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "Allowed tools: {}",
            entry.allowed_tools.join(", ")
        ));
    }
    if !entry.paths.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "Paths: {}",
            entry.paths.join(", ")
        ));
    }
    if !entry.mcp.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "MCP: {}",
            entry.mcp.join(", ")
        ));
    }
    if !entry.requires_mcp.is_empty() {
        lines.push(burin_tui_util::localized_format!(
            "Requires MCP: {}",
            entry.requires_mcp.join(", ")
        ));
    }
    lines.push(burin_tui_util::localized_format!(
        "User-invocable: {}",
        if entry.user_invocable {
            burin_tui_util::localization::translate("yes")
        } else {
            burin_tui_util::localization::translate("no")
        }
    ));
    lines.push(burin_tui_util::localized_format!(
        "Model invocation: {}",
        super::util::enabled_word(!entry.disable_model_invocation)
    ));
    if !entry.metadata.is_empty() {
        let keys = entry
            .metadata
            .keys()
            .cloned()
            .collect::<Vec<_>>()
            .join(", ");
        lines.push(burin_tui_util::localized_format!(
            "Metadata: {keys}",
            keys = keys
        ));
    }
    lines.push(String::new());
    lines.push(body);
    Ok(lines.join("\n"))
}

fn format_skill_run_prompt(
    entry: &SkillCatalogEntry,
    args: &[String],
    session_id: Option<&str>,
) -> String {
    let mut body = burin_tui_commands::render_custom_command(&entry.body, args);
    if let Some(skill_dir) = entry.skill_file.parent() {
        body = body.replace("${HARN_SKILL_DIR}", &skill_dir.to_string_lossy());
    }
    if let Some(session_id) = session_id {
        body = body.replace("${HARN_SESSION_ID}", session_id);
    }

    let mut lines = vec![
        format!("## Loaded skill `{}`", entry.name),
        String::new(),
        format!("Source: `{}`", entry.id),
        format!("Path: `{}`", entry.skill_file.display()),
        String::new(),
    ];
    if body.trim().is_empty() {
        lines.push("(SKILL.md body is empty.)".to_string());
    } else {
        lines.push(body.trim().to_string());
    }
    if !args.is_empty() {
        lines.extend([
            String::new(),
            "## Invocation arguments".to_string(),
            String::new(),
            args.join(" "),
        ]);
    }
    lines.join("\n")
}

fn skill_metadata_labels(entry: &SkillCatalogEntry) -> Vec<String> {
    let mut labels = Vec::new();
    if !entry.compatibility.is_empty() {
        labels.push(burin_tui_util::localized_format!(
            "compat: {}",
            entry.compatibility.join("/")
        ));
    }
    if let Some(license) = &entry.license {
        labels.push(burin_tui_util::localized_format!(
            "license: {license}",
            license = license
        ));
    }
    if !entry.metadata.is_empty() {
        labels.push(burin_tui_util::localized_format!(
            "metadata: {}",
            entry.metadata.len()
        ));
    }
    if !entry.allowed_tools.is_empty() {
        labels.push(burin_tui_util::localized_format!(
            "tools: {}",
            entry.allowed_tools.len()
        ));
    }
    if !entry.paths.is_empty() {
        labels.push(burin_tui_util::localized_format!(
            "paths: {}",
            entry.paths.len()
        ));
    }
    if !entry.mcp.is_empty() {
        labels.push(burin_tui_util::localized_format!(
            "mcp: {}",
            entry.mcp.len()
        ));
    }
    if !entry.requires_mcp.is_empty() {
        labels.push(burin_tui_util::localized_format!(
            "requires-mcp: {}",
            entry.requires_mcp.len()
        ));
    }
    if !entry.user_invocable {
        labels.push(burin_tui_util::localization::translate("not user-invocable").to_string());
    }
    if entry.disable_model_invocation {
        labels.push("model-off".to_string());
    }
    labels
}

fn scaffold_project_skill(project_root: &str, name: &str) -> Result<PathBuf, String> {
    let name = validate_skill_name(name)?;
    let project_root = fs::canonicalize(Path::new(project_root)).map_err(|error| {
        burin_tui_util::localized_format!("Failed to resolve project root: {error}", error = error)
    })?;
    let agents_dir = project_root.join(".agents");
    ensure_directory_under(&project_root, &agents_dir, "project")?;
    let skill_root = agents_dir.join("skills");
    let canonical_root = ensure_directory_under(&project_root, &skill_root, "project")?;

    let skill_dir = skill_root.join(name);
    ensure_directory_under(&canonical_root, &skill_dir, "skills root")?;

    let skill_file = skill_dir.join("SKILL.md");
    let mut file = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&skill_file)
        .map_err(|error| {
            if error.kind() == io::ErrorKind::AlreadyExists {
                burin_tui_util::localized_format!(
                    "Skill already exists at {}",
                    skill_file.display()
                )
            } else {
                burin_tui_util::localized_format!(
                    "Failed to create {}: {error}",
                    skill_file.display(),
                    error = error
                )
            }
        })?;
    file.write_all(skill_template(name).as_bytes())
        .map_err(|error| {
            burin_tui_util::localized_format!(
                "Failed to write {}: {error}",
                skill_file.display(),
                error = error
            )
        })?;
    Ok(skill_file)
}

fn ensure_directory_under(root: &Path, path: &Path, root_label: &str) -> Result<PathBuf, String> {
    match fs::symlink_metadata(path) {
        Ok(metadata) if metadata.file_type().is_symlink() => {
            return Err(burin_tui_util::localized_format!(
                "Path is a symlink: {}",
                path.display()
            ));
        }
        Ok(metadata) if !metadata.is_dir() => {
            return Err(burin_tui_util::localized_format!(
                "Path already exists: {}",
                path.display()
            ));
        }
        Ok(_) => {}
        Err(error) if error.kind() == io::ErrorKind::NotFound => {
            fs::create_dir(path).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Failed to create {}: {error}",
                    path.display(),
                    error = error
                )
            })?;
        }
        Err(error) => {
            return Err(burin_tui_util::localized_format!(
                "Failed to inspect {}: {error}",
                path.display(),
                error = error
            ));
        }
    }
    let canonical = fs::canonicalize(path).map_err(|error| {
        burin_tui_util::localized_format!(
            "Failed to resolve {}: {error}",
            path.display(),
            error = error
        )
    })?;
    if !canonical.starts_with(root) {
        return Err(burin_tui_util::localized_format!(
            "Refusing to scaffold outside the {root_label}: {}",
            canonical.display(),
            root_label = root_label
        ));
    }
    Ok(canonical)
}

fn validate_skill_name(name: &str) -> Result<&str, String> {
    let name = name.trim();
    if name.is_empty() {
        return Err(burin_tui_util::localization::translate(SKILL_CREATE_USAGE).to_string());
    }
    let valid = name
        .chars()
        .all(|ch| ch.is_ascii_alphanumeric() || matches!(ch, '-' | '_' | '.'));
    if !valid || name == "." || name == ".." || name.starts_with('.') {
        return Err(burin_tui_util::localization::translate(
            "Skill name must use ASCII letters, numbers, dash, underscore, or dot.",
        )
        .to_string());
    }
    Ok(name)
}

fn skill_template(name: &str) -> String {
    format!(
        "---\nname: {name}\ndescription: Describe when to use this skill.\n---\n\n# {name}\n\nDescribe the workflow, constraints, and examples the agent should follow.\n"
    )
}

fn resolve_skill<'a>(
    catalog: &'a SkillCatalog,
    target: &str,
) -> Result<&'a SkillCatalogEntry, String> {
    resolve_skill_for_usage(catalog, target, "Usage: /skill show <id-or-name>")
}

fn resolve_skill_for_usage<'a>(
    catalog: &'a SkillCatalog,
    target: &str,
    usage: &str,
) -> Result<&'a SkillCatalogEntry, String> {
    let target = target.trim();
    if target.is_empty() {
        return Err(usage.to_string());
    }
    if let Some(entry) = catalog.entries.iter().find(|entry| entry.id == target) {
        return Ok(entry);
    }
    let matches = catalog
        .entries
        .iter()
        .filter(|entry| entry.name == target)
        .collect::<Vec<_>>();
    match matches.as_slice() {
        [entry] => Ok(entry),
        [] => Err(burin_tui_util::localized_format!(
            "No skill found for `{target}`. Use /skill list to see resolved skill ids.",
            target = target
        )),
        many => Err(burin_tui_util::localized_format!(
            "Multiple skills named `{target}`: {}. Use the full <source>:<name> id.",
            many.iter()
                .map(|entry| entry.id.as_str())
                .collect::<Vec<_>>()
                .join(", "),
            target = target
        )),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn entry(id: &str, name: &str, summary: &str) -> SkillCatalogEntry {
        SkillCatalogEntry {
            id: id.to_string(),
            name: name.to_string(),
            source: id.split(':').next().unwrap_or("").to_string(),
            skill_file: std::path::PathBuf::from("/tmp/skills/test/SKILL.md"),
            summary: summary.to_string(),
            description: summary.to_string(),
            body: summary.to_string(),
            license: None,
            compatibility: Vec::new(),
            metadata: serde_json::Map::new(),
            when_to_use: None,
            allowed_tools: Vec::new(),
            paths: Vec::new(),
            mcp: Vec::new(),
            requires_mcp: Vec::new(),
            user_invocable: true,
            disable_model_invocation: false,
            frontmatter: serde_json::Map::new(),
        }
    }

    #[test]
    fn skills_toggle_reports_and_mutates_session_controls() {
        let controls = HostSessionControls::default();
        let catalog = SkillCatalog {
            summary: Some("Roots: 1 active skill root(s)".to_string()),
            total: 2,
            entries: vec![
                entry("burin:rust-cli", "rust-cli", "Rust CLI"),
                entry("burin-user:python-cli", "python-cli", "Python CLI"),
            ],
            ..SkillCatalog::default()
        };

        let status = skills_status(controls.project_skills_enabled(), &catalog);
        assert_eq!(
            status,
            "Project/user SKILL.md catalog injection is enabled. 2 resolved skill(s). Roots: 1 active skill root(s) Bundled language and environment cards still follow project signals. Use /skills explain to see the active cards; /skill list or /skill-catalog inspect the catalog; /skill run <id-or-name> invokes one explicitly. Use /skills off to omit project/user SKILL.md entries from future turns."
        );

        let project = tempfile::TempDir::new().expect("project");
        let _off = run_skills_command(
            &controls,
            &project.path().to_string_lossy(),
            &[],
            &["off".to_string()],
        )
        .unwrap();
        assert!(!controls.project_skills_enabled());
        let _on = run_skills_command(
            &controls,
            &project.path().to_string_lossy(),
            &[],
            &["enable".to_string()],
        )
        .unwrap();
        assert!(controls.project_skills_enabled());
        assert_eq!(
            run_skills_command(&controls, "", &[], &["bogus".to_string()]).unwrap(),
            SKILLS_USAGE
        );
    }

    #[test]
    fn skills_active_reports_runtime_receipts() {
        let active = vec![
            ActiveSkillSnapshot::new(
                "zsh-scripting",
                2,
                Some("Detected zsh shell and shell-loop task.".to_string()),
            )
            .with_allowed_tools(vec!["run".to_string(), "edit".to_string()]),
            ActiveSkillSnapshot::new("git-pr-lifecycle", 1, None),
        ];

        let rendered = skills_active_status(&active);

        assert!(rendered.contains("Active runtime skills: 2."));
        assert!(rendered.contains("- zsh-scripting (iteration 2)"));
        assert!(rendered.contains("Reason: Detected zsh shell and shell-loop task."));
        assert!(rendered.contains("Scoped tools: run, edit"));
        assert!(rendered.contains("- git-pr-lifecycle (iteration 1)"));
    }

    #[test]
    fn skills_active_empty_points_to_explain_preview() {
        let rendered = skills_active_status(&[]);

        assert!(rendered.contains("No runtime skills are active."));
        assert!(rendered.contains("/skills explain <task>"));
    }

    #[test]
    fn parses_skills_explain_task_text() {
        assert_eq!(
            parse_skills_explain_task(&["explain".to_string()]).unwrap(),
            None
        );
        assert_eq!(
            parse_skills_explain_task(&[
                "explain".to_string(),
                "--task".to_string(),
                "Open".to_string(),
                "a".to_string(),
                "PR".to_string(),
            ])
            .unwrap()
            .as_deref(),
            Some("Open a PR")
        );
        assert!(parse_skills_explain_task(&["explain".to_string(), "--task".to_string()]).is_err());
        assert_eq!(
            parse_skills_explain_task(&[
                "explain".to_string(),
                "Open".to_string(),
                "a".to_string(),
                "PR".to_string(),
            ])
            .unwrap()
            .as_deref(),
            Some("Open a PR")
        );
    }

    #[test]
    fn resolves_skill_by_exact_id_or_unique_name() {
        let catalog = SkillCatalog {
            entries: vec![
                entry("burin:rust-cli", "rust-cli", "Rust CLI"),
                entry("burin-user:python-cli", "python-cli", "Python CLI"),
            ],
            total: 2,
            ..SkillCatalog::default()
        };

        assert_eq!(
            resolve_skill(&catalog, "burin:rust-cli").unwrap().id,
            "burin:rust-cli"
        );
        assert_eq!(
            resolve_skill(&catalog, "python-cli").unwrap().id,
            "burin-user:python-cli"
        );
    }

    #[test]
    fn skill_run_resolution_failure_points_to_skill_list() {
        let catalog = SkillCatalog {
            entries: vec![entry("burin:rust-cli", "rust-cli", "Rust CLI")],
            total: 1,
            ..SkillCatalog::default()
        };

        let error = resolve_skill_for_usage(&catalog, "python-cli", SKILL_RUN_USAGE).unwrap_err();

        assert!(error.contains("No skill found for `python-cli`"));
        assert!(error.contains("/skill list"));
    }

    #[test]
    fn skill_run_prompt_substitutes_arguments_and_runtime_tokens() {
        let mut skill = entry(
            "burin-project:ship",
            "ship",
            "Ship $ARGUMENTS from $1 in ${HARN_SKILL_DIR} for ${HARN_SESSION_ID}.",
        );
        skill.skill_file = std::path::PathBuf::from("/tmp/project/.claude/skills/ship/SKILL.md");
        let args = vec!["api".to_string(), "carefully".to_string()];

        let prompt = format_skill_run_prompt(&skill, &args, Some("session-1"));

        assert!(prompt.contains("## Loaded skill `ship`"));
        assert!(prompt.contains("Source: `burin-project:ship`"));
        assert!(prompt.contains(
            "Ship api carefully from api in /tmp/project/.claude/skills/ship for session-1."
        ));
        assert!(prompt.contains("## Invocation arguments\n\napi carefully"));
    }

    #[test]
    fn skill_prompt_stays_canonical_across_interface_languages() {
        if std::env::var_os("BURIN_SKILL_PROMPT_CHILD").is_some() {
            localized_skill_prompt_child();
            return;
        }
        for language in ["en", "ja", "de"] {
            let output = std::process::Command::new(std::env::current_exe().unwrap())
                .args([
                    "--exact",
                    "commands::skills::tests::skill_prompt_stays_canonical_across_interface_languages",
                    "--nocapture",
                ])
                .env("BURIN_LOCALE", language)
                .env("BURIN_SKILL_PROMPT_CHILD", language)
                .output()
                .unwrap();
            assert!(
                output.status.success(),
                "{language}: {}",
                String::from_utf8_lossy(&output.stdout)
            );
            assert!(
                String::from_utf8_lossy(&output.stdout).contains("CANONICAL_SKILL_PROMPT_REACHED")
            );
        }
    }

    fn localized_skill_prompt_child() {
        use burin_tui_util::localization::{locale, translate, Locale};
        let expected = match std::env::var("BURIN_SKILL_PROMPT_CHILD").unwrap().as_str() {
            "en" => Locale::En,
            "ja" => Locale::Ja,
            "de" => Locale::De,
            other => panic!("unexpected locale {other}"),
        };
        assert_eq!(locale(), expected);
        let mut skill = entry("burin-project:raw-skill", "raw-skill", "Raw skill metadata");
        skill.body.clear();
        let prompt = format_skill_run_prompt(
            &skill,
            &["RAW_USER_ARGUMENT".into()],
            Some("raw-session-id"),
        );
        assert!(prompt.contains("## Loaded skill `raw-skill`"));
        assert!(prompt.contains("Source: `burin-project:raw-skill`"));
        assert!(prompt.contains("(SKILL.md body is empty.)"));
        assert!(prompt.contains("## Invocation arguments\n\nRAW_USER_ARGUMENT"));
        if expected != Locale::En {
            assert_ne!(
                translate("(SKILL.md body is empty.)"),
                "(SKILL.md body is empty.)"
            );
        }
        println!("CANONICAL_SKILL_PROMPT_REACHED body=true args=true");
    }

    #[test]
    fn skill_list_and_show_surface_portable_metadata_labels() {
        let mut skill = entry("agents-project:portable", "portable", "Portable ops");
        let dir = tempfile::TempDir::new().expect("skill dir");
        let skill_file = dir.path().join("SKILL.md");
        std::fs::write(&skill_file, "---\nname: portable\n---\nPortable ops").expect("write skill");
        skill.skill_file = skill_file;
        skill.license = Some("MIT".to_string());
        skill.compatibility = vec!["opencode".to_string(), "claude-code".to_string()];
        skill.when_to_use = Some("Use for portable skill debugging.".to_string());
        skill.allowed_tools = vec!["run".to_string(), "look".to_string()];
        skill.paths = vec!["package.json".to_string(), ".github/**".to_string()];
        skill.mcp = vec!["github".to_string()];
        skill.requires_mcp = vec!["linear".to_string()];
        skill.user_invocable = false;
        skill.disable_model_invocation = true;
        skill.metadata.insert(
            "short-description".to_string(),
            serde_json::json!("Portable ops"),
        );
        let catalog = SkillCatalog {
            entries: vec![skill.clone()],
            total: 1,
            ..SkillCatalog::default()
        };

        let list = format_skill_list(&catalog);
        assert!(list.contains("- agents-project:portable ["));
        assert!(list.contains("compat: opencode/claude-code"));
        assert!(list.contains("license: MIT"));
        assert!(list.contains("metadata: 1"));
        assert!(list.contains("tools: 2"));
        assert!(list.contains("paths: 2"));
        assert!(list.contains("mcp: 1"));
        assert!(list.contains("requires-mcp: 1"));
        assert!(list.contains("not user-invocable"));
        assert!(list.contains("model-off"));

        let show = format_skill_show(&skill).unwrap();
        assert!(show.contains("License: MIT"));
        assert!(show.contains("Compatibility: opencode, claude-code"));
        assert!(show.contains("When to use: Use for portable skill debugging."));
        assert!(show.contains("Allowed tools: run, look"));
        assert!(show.contains("Paths: package.json, .github/**"));
        assert!(show.contains("MCP: github"));
        assert!(show.contains("Requires MCP: linear"));
        assert!(show.contains("User-invocable: no"));
        assert!(show.contains("Model invocation: disabled"));
        assert!(show.contains("Metadata: short-description"));
    }

    #[test]
    fn scaffold_project_skill_refuses_to_overwrite_existing_skill() {
        let project = tempfile::TempDir::new().expect("project");
        let first = scaffold_project_skill(&project.path().to_string_lossy(), "ship")
            .expect("create skill");
        std::fs::write(&first, "keep me").expect("replace first body");

        let error = scaffold_project_skill(&project.path().to_string_lossy(), "ship")
            .expect_err("collision");

        assert!(error.contains("Skill already exists at"));
        assert_eq!(std::fs::read_to_string(first).unwrap(), "keep me");
    }

    #[test]
    fn rejects_ambiguous_skill_names() {
        let catalog = SkillCatalog {
            entries: vec![
                entry("burin:build", "build", "Bundled"),
                entry("burin-user:build", "build", "User"),
            ],
            total: 2,
            ..SkillCatalog::default()
        };

        let error = resolve_skill(&catalog, "build").unwrap_err();
        assert!(error.contains("Multiple skills named `build`"));
        assert!(error.contains("burin:build"));
        assert!(error.contains("burin-user:build"));
    }
}
