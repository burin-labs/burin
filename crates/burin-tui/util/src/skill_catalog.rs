//! Shared SKILL.md discovery for the Rust TUI surfaces.
//!
//! The interactive app uses this for `/skill` and catalog overlays; the host
//! responder uses the same records for Harn's `project.skills` callback. Keeping
//! the filesystem scan here prevents the regular and headless engine paths from
//! drifting.

use crate::paths::sorted_dir_paths;
use burin_tui_frontmatter as frontmatter;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use crate::{
    paths::{self, home_dir},
    text::first_line,
};
use serde::Serialize;
use serde_json::{Map, Number, Value};

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct SkillCatalog {
    pub summary: Option<String>,
    pub total: usize,
    pub entries: Vec<SkillCatalogEntry>,
    pub empty_message: String,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SkillCatalogEntry {
    pub id: String,
    pub name: String,
    pub source: String,
    #[serde(rename = "absolutePath", serialize_with = "serialize_skill_path")]
    pub skill_file: PathBuf,
    pub summary: String,
    pub description: String,
    pub body: String,
    pub license: Option<String>,
    pub compatibility: Vec<String>,
    pub metadata: Map<String, Value>,
    pub when_to_use: Option<String>,
    pub allowed_tools: Vec<String>,
    pub paths: Vec<String>,
    /// MCP server names this skill makes available while active
    /// (`mcp:` frontmatter). The pipeline's host adapter forwards these to
    /// Harn's `skill_define` so the named servers' tools enter the turn's
    /// tool surface when the skill activates.
    pub mcp: Vec<String>,
    /// MCP server names this skill REQUIRES to function (`requires-mcp:`
    /// frontmatter). Harn boots these on activation; the skill is unusable
    /// without them.
    #[serde(rename = "requiresMCP")]
    pub requires_mcp: Vec<String>,
    pub user_invocable: bool,
    pub disable_model_invocation: bool,
    pub frontmatter: Map<String, Value>,
}

fn serialize_skill_path<S: serde::Serializer>(
    path: &PathBuf,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    url::Url::from_file_path(path)
        .map_err(|_| serde::ser::Error::custom("skill path must be absolute"))?
        .as_str()
        .serialize(serializer)
}

pub struct SkillCatalogRoots<'a> {
    pub project: Option<&'a Path>,
    pub home: Option<&'a Path>,
    pub burin_home: Option<&'a Path>,
    pub bundled: Option<&'a Path>,
}

pub fn skill_catalog(project_root: &str) -> SkillCatalog {
    skill_catalog_with_body_mode(project_root, SkillBodyMode::Full)
}

pub fn skill_catalog_metadata(project_root: &str) -> SkillCatalog {
    skill_catalog_with_body_mode(project_root, SkillBodyMode::MetadataOnly)
}

/// Return the small, body-free catalog projection used by readiness probes.
pub fn skill_catalog_diagnostics(project_root: &str) -> Value {
    let catalog = skill_catalog_metadata(project_root);
    Value::Object(Map::from_iter([
        (
            "total".to_string(),
            Value::Number(Number::from(catalog.total)),
        ),
        (
            "entries".to_string(),
            Value::Array(
                catalog
                    .entries
                    .into_iter()
                    .map(|entry| {
                        Value::Object(Map::from_iter([
                            ("id".to_string(), Value::String(entry.id)),
                            ("name".to_string(), Value::String(entry.name)),
                            ("source".to_string(), Value::String(entry.source)),
                        ]))
                    })
                    .collect(),
            ),
        ),
    ]))
}

fn skill_catalog_with_body_mode(project_root: &str, body_mode: SkillBodyMode) -> SkillCatalog {
    let project_root = Path::new(project_root);
    let home = home_dir();
    let burin_home = paths::burin_home();
    let bundled = resolve_bundled_skills_root(project_root);
    discover_skill_catalog(
        SkillCatalogRoots {
            project: crate::workspace_authority::project_config_readable(project_root)
                .then_some(project_root),
            home: home.as_deref(),
            burin_home: burin_home.as_deref(),
            bundled: bundled.as_deref(),
        },
        body_mode,
    )
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
pub enum SkillBodyMode {
    Full,
    MetadataOnly,
}

struct SkillCatalogSource {
    root: PathBuf,
    label: &'static str,
    project_boundary: Option<PathBuf>,
    /// Precedence rank for name-collision resolution: lower wins. Project
    /// roots (rank 0) shadow user roots (rank 1), which shadow bundled
    /// (rank 2). This is the single precedence scheme — it is applied here,
    /// at the host catalog source, so the merged Harn registry and every
    /// `load_skill` lookup downstream see exactly one entry per name.
    precedence_rank: u8,
}

/// Precedence tier for a discovery scope. Project-local skills win over the
/// user's global skills, which win over Burin's bundled scaffolders. The same
/// tiers apply to every host's already-collapsed catalog.
const PRECEDENCE_PROJECT: u8 = 0;
const PRECEDENCE_USER: u8 = 1;
const PRECEDENCE_BUNDLED: u8 = 2;

fn project_skill_catalog_sources(project_root: &Path) -> Vec<SkillCatalogSource> {
    let Ok(boundary) = fs::canonicalize(project_root) else {
        return Vec::new();
    };
    [
        (".burin", "burin-project"),
        (".agents", "agents-project"),
        (".opencode", "opencode-project"),
        (".claude", "claude-project"),
        (".codex", "codex-project"),
    ]
    .into_iter()
    .map(|(dir, label)| SkillCatalogSource {
        root: project_root.join(dir).join("skills"),
        label,
        project_boundary: Some(boundary.clone()),
        precedence_rank: PRECEDENCE_PROJECT,
    })
    .collect()
}

pub fn discover_skill_catalog(
    roots: SkillCatalogRoots<'_>,
    body_mode: SkillBodyMode,
) -> SkillCatalog {
    let mut sources = Vec::new();
    if let Some(root) = roots.bundled {
        sources.push(SkillCatalogSource {
            root: root.to_path_buf(),
            label: "burin",
            project_boundary: None,
            precedence_rank: PRECEDENCE_BUNDLED,
        });
    }
    if let Some(home) = roots.burin_home {
        sources.push(SkillCatalogSource {
            root: home.join("skills"),
            label: "burin-user",
            project_boundary: None,
            precedence_rank: PRECEDENCE_USER,
        });
    }
    if let Some(home) = roots.home {
        sources.extend([
            SkillCatalogSource {
                root: home.join(".agents").join("skills"),
                label: "agents-user",
                project_boundary: None,
                precedence_rank: PRECEDENCE_USER,
            },
            SkillCatalogSource {
                root: home.join(".config").join("opencode").join("skills"),
                label: "opencode-user",
                project_boundary: None,
                precedence_rank: PRECEDENCE_USER,
            },
            SkillCatalogSource {
                root: home.join(".claude").join("skills"),
                label: "claude-user",
                project_boundary: None,
                precedence_rank: PRECEDENCE_USER,
            },
            SkillCatalogSource {
                root: home.join(".codex").join("skills"),
                label: "codex-user",
                project_boundary: None,
                precedence_rank: PRECEDENCE_USER,
            },
        ]);
    }
    // A data-only workspace contributes no skills: they outrank bundled ones
    // of the same name and can bind MCP servers.
    let project_skill_sources = if let Some(project_root) = roots.project {
        project_skill_catalog_sources(project_root)
    } else {
        Vec::new()
    };
    sources.extend(project_skill_sources);
    let active_roots = sources.iter().filter(|source| source.root.is_dir()).count();
    let scanned = sources
        .iter()
        .flat_map(|source| {
            scan_skill_source(source, body_mode)
                .into_iter()
                .map(move |entry| (source.precedence_rank, entry))
        })
        .collect::<Vec<_>>();
    let mut entries = collapse_by_precedence(scanned);
    entries.sort_by(|lhs, rhs| lhs.id.cmp(&rhs.id));
    SkillCatalog {
        summary: Some(format!("Roots: {active_roots} active skill root(s)")),
        total: entries.len(),
        entries,
        empty_message: "No skills were found in bundled, user, or project skill roots.".to_string(),
    }
}

/// Collapse the scanned `(precedence_rank, entry)` rows to one entry per bare
/// skill `name`. The lowest rank wins (project > user > bundled); ties keep the
/// first-scanned source, which is deterministic because the source list is
/// built in a fixed order. This is the *only* dedup step — both a true
/// content-duplicate (same skill installed under two roots) and a name
/// collision (two different skills sharing a name) resolve here, identically,
/// so the merged Harn registry and every `load_skill` lookup downstream never
/// see two entries under one name.
fn collapse_by_precedence(scanned: Vec<(u8, SkillCatalogEntry)>) -> Vec<SkillCatalogEntry> {
    let mut winners: Vec<(u8, SkillCatalogEntry)> = Vec::new();
    for (rank, entry) in scanned {
        match winners.iter_mut().find(|(_, kept)| kept.name == entry.name) {
            Some(slot) => {
                if rank < slot.0 {
                    *slot = (rank, entry);
                }
            }
            None => winners.push((rank, entry)),
        }
    }
    winners.into_iter().map(|(_, entry)| entry).collect()
}

fn scan_skill_source(
    source: &SkillCatalogSource,
    body_mode: SkillBodyMode,
) -> Vec<SkillCatalogEntry> {
    if !source.root.is_dir() {
        return Vec::new();
    }
    let resolved_root = if let Some(boundary) = &source.project_boundary {
        match fs::canonicalize(&source.root) {
            Ok(root) if root.starts_with(boundary) => Some(root),
            _ => return Vec::new(),
        }
    } else {
        None
    };
    let mut rows = Vec::new();
    for path in sorted_dir_paths(&source.root) {
        let Some(folder_name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        let is_dir = fs::metadata(&path)
            .map(|metadata| metadata.is_dir())
            .unwrap_or(false);
        if !is_dir {
            continue;
        }
        let skill_file = path.join("SKILL.md");
        if !skill_file.is_file() {
            continue;
        }
        if let Some(root) = &resolved_root {
            let Ok(resolved_skill) = fs::canonicalize(&skill_file) else {
                continue;
            };
            if !resolved_skill.starts_with(root) {
                continue;
            }
        }
        let Some(parsed) = parse_skill_file(&skill_file, folder_name, body_mode) else {
            continue;
        };
        rows.push(SkillCatalogEntry {
            id: format!("{}:{}", source.label, parsed.name),
            name: parsed.name,
            source: source.label.to_string(),
            skill_file,
            summary: parsed.summary,
            description: parsed.description,
            body: parsed.body,
            license: parsed.license,
            compatibility: parsed.compatibility,
            metadata: parsed.metadata,
            when_to_use: parsed.when_to_use,
            allowed_tools: parsed.allowed_tools,
            paths: parsed.paths,
            mcp: parsed.mcp,
            requires_mcp: parsed.requires_mcp,
            user_invocable: parsed.user_invocable,
            disable_model_invocation: parsed.disable_model_invocation,
            frontmatter: parsed.frontmatter,
        });
    }
    rows
}

fn resolve_bundled_skills_root(project_root: &Path) -> Option<PathBuf> {
    let project_relative = project_root
        .join("Sources")
        .join("BurinCore")
        .join("Resources")
        .join("skills");
    if project_relative.is_dir()
        && crate::workspace_authority::project_config_readable(project_root)
    {
        return Some(paths::normalize(project_relative));
    }
    for candidate in paths::bundled_resource_candidates("skills", "skills") {
        if candidate.is_dir() {
            return Some(paths::normalize(candidate));
        }
    }
    paths::find_repo_dir("Sources/BurinCore/Resources/skills")
}

#[derive(Default)]
struct ParsedSkillFile {
    name: String,
    summary: String,
    description: String,
    body: String,
    license: Option<String>,
    compatibility: Vec<String>,
    metadata: Map<String, Value>,
    when_to_use: Option<String>,
    allowed_tools: Vec<String>,
    paths: Vec<String>,
    mcp: Vec<String>,
    requires_mcp: Vec<String>,
    user_invocable: bool,
    disable_model_invocation: bool,
    frontmatter: Map<String, Value>,
}

fn parse_skill_file(
    path: &Path,
    fallback_name: &str,
    body_mode: SkillBodyMode,
) -> Option<ParsedSkillFile> {
    let text = read_skill_text(path, body_mode);
    let (header, body) = frontmatter::split(&text).unwrap_or(("", &text));
    let doc = frontmatter::Frontmatter::parse(header).ok()?;
    let name = doc
        .text("name")
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| fallback_name.to_string());
    let description = doc.text("description").unwrap_or_default();
    let license = doc.text("license").filter(|value| !value.is_empty());
    let compatibility = doc.list("compatibility", |value| vec![value]);
    let metadata = doc.map("metadata");
    let when_to_use = doc.text("when-to-use").filter(|value| !value.is_empty());
    let allowed_tools = doc.list("allowed-tools", |value| vec![value]);
    let paths = doc.list("paths", |value| vec![value]);
    let mcp = doc.list("mcp", |value| vec![value]);
    let requires_mcp = doc.list("requires-mcp", |value| vec![value]);
    let user_invocable = doc.boolean("user-invocable").unwrap_or(true);
    let disable_model_invocation = doc.boolean("disable-model-invocation").unwrap_or(false);
    let summary = if description.is_empty() {
        first_body_line(body)
    } else {
        description.clone()
    };
    let body = if body_mode == SkillBodyMode::Full {
        body.trim().to_string()
    } else {
        String::new()
    };

    Some(ParsedSkillFile {
        name,
        summary,
        description,
        body,
        license,
        compatibility,
        metadata,
        when_to_use,
        allowed_tools,
        paths,
        mcp,
        requires_mcp,
        user_invocable,
        disable_model_invocation,
        frontmatter: doc.into_fields(),
    })
}

fn read_skill_text(path: &Path, body_mode: SkillBodyMode) -> String {
    if body_mode == SkillBodyMode::Full {
        return fs::read_to_string(path).unwrap_or_default();
    }
    read_skill_metadata_text(path).unwrap_or_default()
}

const METADATA_READ_LIMIT: usize = 256 * 1024;
const METADATA_READ_CHUNK: usize = 8 * 1024;
const METADATA_BODY_PREVIEW_BYTES: usize = 4 * 1024;

fn read_skill_metadata_text(path: &Path) -> std::io::Result<String> {
    let mut file = fs::File::open(path)?;
    let mut buffer = Vec::new();
    loop {
        let remaining = METADATA_READ_LIMIT.saturating_sub(buffer.len());
        if remaining == 0 {
            break;
        }
        let mut chunk = vec![0; remaining.min(METADATA_READ_CHUNK)];
        let read = file.read(&mut chunk)?;
        if read == 0 {
            break;
        }
        buffer.extend_from_slice(&chunk[..read]);
        if let Some(frontmatter_end) = frontmatter_end_offset(&buffer) {
            let keep = buffer
                .len()
                .min(frontmatter_end + METADATA_BODY_PREVIEW_BYTES);
            buffer.truncate(keep);
            break;
        }
    }
    Ok(String::from_utf8_lossy(&buffer).into_owned())
}

fn frontmatter_end_offset(buffer: &[u8]) -> Option<usize> {
    let text = std::str::from_utf8(buffer).ok()?;
    let (_, body) = frontmatter::split(text)?;
    Some(text.len() - body.len())
}

fn first_body_line(body: &str) -> String {
    body.lines()
        .map(str::trim)
        .find(|line| !line.is_empty() && !line.starts_with('#'))
        .unwrap_or("")
        .to_string()
}

pub fn one_line_preview(text: &str) -> String {
    let preview = first_line(text);
    if preview.len() > 96 {
        format!("{}...", preview.chars().take(93).collect::<String>())
    } else {
        preview.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn skill_catalog_from_roots(
        project: &Path,
        home: Option<&Path>,
        bundled: Option<&Path>,
        mode: SkillBodyMode,
    ) -> SkillCatalog {
        let burin_home = home.map(|home| home.join(".burin"));
        discover_skill_catalog(
            SkillCatalogRoots {
                project: Some(project),
                home,
                bundled,
                burin_home: burin_home.as_deref(),
            },
            mode,
        )
    }

    fn catalog_entry(text: &str, mode: SkillBodyMode) -> SkillCatalogEntry {
        let project = tempfile::tempdir().unwrap();
        write_skill(&project.path().join(".agents/skills"), "fixture", text);
        let catalog = skill_catalog_from_roots(project.path(), None, None, mode);
        assert_eq!(catalog.entries.len(), 1);
        catalog.entries.into_iter().next().unwrap()
    }

    #[test]
    fn bug_regression_commented_activation_flags_keep_a_skill_manual_only() {
        let entry = catalog_entry(
            "---\nname: fixture\nuser-invocable: false # internal\ndisable-model-invocation: true # ask first\n---\nBody",
            SkillBodyMode::Full,
        );
        assert!(!entry.user_invocable);
        assert!(entry.disable_model_invocation);
    }

    #[test]
    fn bug_regression_quoted_skill_text_keeps_apostrophes_and_decodes_escapes() {
        let entry = catalog_entry(
            "---\nname: fixture\ndescription: 'Review the developer''s changes'\nwhen-to-use: \"A task\\nwith two lines\"\n---\nBody",
            SkillBodyMode::Full,
        );
        assert_eq!(entry.description, "Review the developer's changes");
        assert_eq!(entry.when_to_use.as_deref(), Some("A task\nwith two lines"));
    }

    #[test]
    fn bug_regression_yaml_sequences_keep_required_servers_and_path_patterns() {
        let entry = catalog_entry(
            "---\nname: fixture\nrequires-mcp:\n- docs\n\n- github\npaths: [\n  'src/{one,two}/**',\n  'tests/**'\n]\n---\nBody",
            SkillBodyMode::Full,
        );
        assert_eq!(entry.requires_mcp, ["docs", "github"]);
        assert_eq!(entry.paths, ["src/{one,two}/**", "tests/**"]);
    }

    #[test]
    fn bug_regression_metadata_preserves_quoted_versions_and_nested_records() {
        let entry = catalog_entry(
            "---\nname: fixture\nmetadata:\n  version: '0012'\n  checks:\n    - name: lint\n      required: true\n    - name: test\n      args: [1, false]\n  release: {name: 'one, two', tags: [stable, tested]}\n---\nBody",
            SkillBodyMode::Full,
        );
        assert_eq!(entry.metadata["version"], serde_json::json!("0012"));
        assert_eq!(
            entry.metadata["checks"],
            serde_json::json!([
                {"name": "lint", "required": true},
                {"name": "test", "args": [1, false]}
            ])
        );
        assert_eq!(
            entry.metadata["release"],
            serde_json::json!({
                "name": "one, two", "tags": ["stable", "tested"]
            })
        );
    }

    #[test]
    fn bug_regression_indented_fences_stay_in_the_description_and_out_of_the_body() {
        let entry = catalog_entry(
            "---\nname: fixture\ndescription: |-\n  Review Markdown:\n  ---\n  Keep the separator.\ndisable-model-invocation: true\n---\nReal body",
            SkillBodyMode::Full,
        );
        assert_eq!(
            entry.description,
            "Review Markdown:\n---\nKeep the separator."
        );
        assert!(entry.disable_model_invocation);
        assert_eq!(entry.body, "Real body");
    }

    #[test]
    fn bug_regression_a_utf8_bom_does_not_drop_activation_rules_on_either_catalog_path() {
        for mode in [SkillBodyMode::Full, SkillBodyMode::MetadataOnly] {
            let entry = catalog_entry(
                "\u{feff}---\r\nname: named\r\ndisable-model-invocation: true\r\n---\r\nBody",
                mode,
            );
            assert_eq!(entry.name, "named");
            assert!(entry.disable_model_invocation);
        }
    }

    #[test]
    fn skill_catalog_scans_sources_and_parses_frontmatter() {
        let project = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let bundled = tempfile::tempdir().unwrap();
        write_skill(
            bundled.path(),
            "rust-cli",
            "---\nname: rust-cli\ndescription: Build a Rust CLI.\nwhen-to-use: User wants Rust.\nallowed-tools: [run, edit, look]\npaths: [Cargo.toml, src/**/*.rs]\nuser-invocable: false\ndisable-model-invocation: true\n---\n# Rust CLI\n\nBody",
        );
        write_skill(
            &home.path().join(".burin").join("skills"),
            "user-skill",
            "First prose line\n\nBody",
        );
        write_skill(
            &project.path().join(".claude").join("skills"),
            "project-skill",
            "---\nname: project\nallowed_tools:\n  - namespace:read\n---\n# Heading\nProject prose.",
        );
        write_skill(
            &project.path().join(".opencode").join("skills"),
            "opencode-project-skill",
            "---\nname: opencode-project-skill\ndescription: Project OpenCode skill.\n---\nOpenCode project body.",
        );
        write_skill(
            &project.path().join(".codex").join("skills"),
            "codex-project-skill",
            "---\nname: codex-project-skill\ndescription: Project Codex skill.\n---\nCodex project body.",
        );
        write_skill(
            &project.path().join(".burin").join("skills"),
            "mcp-skill",
            "---\nname: mcp-skill\ndescription: Bind an MCP server.\nmcp: [docs]\nrequires-mcp:\n  - docs\n  - github\nallowed-tools: [look, docs__search]\n---\n# MCP\nUse docs.",
        );
        write_skill(
            &project.path().join(".agents").join("skills"),
            "portable",
            "---\nname: portable\ndescription: Portable skill.\nlicense: MIT\ncompatibility: [opencode, claude-code]\nmetadata:\n  short-description: Portable operations\n  priority: 3\n  experimental: true\n  labels:\n    - ops\n    - shell\n---\nPortable body.",
        );

        #[cfg(unix)]
        {
            let outside = tempfile::tempdir().unwrap();
            write_skill(outside.path(), "leak", "secret");
            let project_skills = project.path().join(".burin").join("skills");
            fs::create_dir_all(&project_skills).unwrap();
            std::os::unix::fs::symlink(outside.path().join("leak"), project_skills.join("leak"))
                .unwrap();
        }

        let catalog = skill_catalog_from_roots(
            project.path(),
            Some(home.path()),
            Some(bundled.path()),
            SkillBodyMode::Full,
        );

        assert_eq!(catalog.total, 7);
        let rust = catalog
            .entries
            .iter()
            .find(|entry| entry.id == "burin:rust-cli")
            .expect("bundled rust skill");
        assert_eq!(rust.name, "rust-cli");
        assert_eq!(rust.description, "Build a Rust CLI.");
        assert_eq!(rust.summary, "Build a Rust CLI.");
        assert_eq!(rust.when_to_use.as_deref(), Some("User wants Rust."));
        assert_eq!(rust.allowed_tools, ["run", "edit", "look"]);
        assert_eq!(rust.paths, ["Cargo.toml", "src/**/*.rs"]);
        assert!(!rust.user_invocable);
        assert!(rust.disable_model_invocation);
        assert!(rust.mcp.is_empty());
        assert!(rust.requires_mcp.is_empty());
        assert_eq!(rust.body, "# Rust CLI\n\nBody");
        assert!(rust.skill_file.ends_with("rust-cli/SKILL.md"));

        let mcp_skill = catalog
            .entries
            .iter()
            .find(|entry| entry.id == "burin-project:mcp-skill")
            .expect("project mcp skill");
        assert_eq!(mcp_skill.mcp, ["docs"]);
        assert_eq!(mcp_skill.requires_mcp, ["docs", "github"]);
        assert_eq!(mcp_skill.allowed_tools, ["look", "docs__search"]);

        assert!(catalog.entries.iter().any(|entry| {
            entry.id == "burin-user:user-skill" && entry.summary == "First prose line"
        }));
        assert!(catalog.entries.iter().any(|entry| {
            entry.id == "claude-project:project"
                && entry.summary == "Project prose."
                && entry.allowed_tools == ["namespace:read"]
        }));
        assert!(catalog.entries.iter().any(|entry| {
            entry.id == "opencode-project:opencode-project-skill"
                && entry.summary == "Project OpenCode skill."
        }));
        assert!(catalog.entries.iter().any(|entry| {
            entry.id == "codex-project:codex-project-skill"
                && entry.summary == "Project Codex skill."
        }));
        let portable = catalog
            .entries
            .iter()
            .find(|entry| entry.id == "agents-project:portable")
            .expect("portable skill");
        assert_eq!(portable.license.as_deref(), Some("MIT"));
        assert_eq!(portable.compatibility, ["opencode", "claude-code"]);
        assert_eq!(
            portable.metadata.get("short-description"),
            Some(&Value::String("Portable operations".to_string()))
        );
        assert_eq!(
            portable.metadata.get("priority"),
            Some(&Value::Number(3.into()))
        );
        assert_eq!(
            portable.metadata.get("experimental"),
            Some(&Value::Bool(true))
        );
        assert_eq!(
            portable.metadata.get("labels"),
            Some(&Value::Array(vec![
                Value::String("ops".to_string()),
                Value::String("shell".to_string())
            ]))
        );
        assert!(!catalog
            .entries
            .iter()
            .any(|entry| entry.id.contains("leak")));
    }

    #[test]
    fn metadata_catalog_omits_bodies_but_keeps_activation_fields() {
        let project = tempfile::tempdir().unwrap();
        let heavy_body = "heavy skill body\n".repeat(20_000);
        write_skill(
            &project.path().join(".burin").join("skills"),
            "heavy",
            &format!(
                "---\nname: heavy\ndescription: Large skill.\nwhen-to-use: Task mentions heavy.\nallowed-tools: [read, search]\npaths: [heavy/**]\nmcp: [docs]\nrequires-mcp: [github]\n---\n{heavy_body}"
            ),
        );

        let metadata =
            skill_catalog_from_roots(project.path(), None, None, SkillBodyMode::MetadataOnly);
        let entry = metadata
            .entries
            .iter()
            .find(|entry| entry.name == "heavy")
            .expect("heavy skill");

        assert_eq!(entry.description, "Large skill.");
        assert_eq!(entry.when_to_use.as_deref(), Some("Task mentions heavy."));
        assert_eq!(entry.allowed_tools, ["read", "search"]);
        assert_eq!(entry.paths, ["heavy/**"]);
        assert_eq!(entry.mcp, ["docs"]);
        assert_eq!(entry.requires_mcp, ["github"]);
        assert!(entry.body.is_empty());

        let full = skill_catalog_from_roots(project.path(), None, None, SkillBodyMode::Full);
        let full_entry = full
            .entries
            .iter()
            .find(|entry| entry.name == "heavy")
            .expect("heavy skill");
        assert!(full_entry.body.contains("heavy skill body"));
    }

    #[test]
    fn name_collision_resolves_project_over_user_over_bundled() {
        let project = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let bundled = tempfile::tempdir().unwrap();
        // Same skill name authored in three tiers with distinct bodies.
        write_skill(
            bundled.path(),
            "deploy",
            "---\nname: deploy\ndescription: bundled deploy\n---\nBundled body.",
        );
        write_skill(
            &home.path().join(".claude").join("skills"),
            "deploy",
            "---\nname: deploy\ndescription: user deploy\n---\nUser body.",
        );
        write_skill(
            &project.path().join(".claude").join("skills"),
            "deploy",
            "---\nname: deploy\ndescription: project deploy\n---\nProject body.",
        );

        let catalog = skill_catalog_from_roots(
            project.path(),
            Some(home.path()),
            Some(bundled.path()),
            SkillBodyMode::Full,
        );

        // Exactly one `deploy` survives — the project copy.
        let deploys: Vec<_> = catalog
            .entries
            .iter()
            .filter(|entry| entry.name == "deploy")
            .collect();
        assert_eq!(deploys.len(), 1, "one entry per name after collapse");
        assert_eq!(deploys[0].source, "claude-project");
        assert_eq!(deploys[0].description, "project deploy");
        assert_eq!(deploys[0].body, "Project body.");
    }

    #[test]
    fn name_collision_resolves_user_over_bundled_when_no_project() {
        let project = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        let bundled = tempfile::tempdir().unwrap();
        write_skill(
            bundled.path(),
            "deploy",
            "---\nname: deploy\ndescription: bundled deploy\n---\nBundled body.",
        );
        write_skill(
            &home.path().join(".burin").join("skills"),
            "deploy",
            "---\nname: deploy\ndescription: user deploy\n---\nUser body.",
        );

        let catalog = skill_catalog_from_roots(
            project.path(),
            Some(home.path()),
            Some(bundled.path()),
            SkillBodyMode::Full,
        );
        let deploys: Vec<_> = catalog
            .entries
            .iter()
            .filter(|entry| entry.name == "deploy")
            .collect();
        assert_eq!(deploys.len(), 1);
        assert_eq!(deploys[0].source, "burin-user");
        assert_eq!(deploys[0].description, "user deploy");
    }

    #[test]
    fn same_tier_collision_prefers_agents_root_over_tool_specific_roots() {
        let project = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        write_skill(
            &project.path().join(".claude").join("skills"),
            "deploy",
            "---\nname: deploy\ndescription: claude project deploy\n---\nClaude body.",
        );
        write_skill(
            &project.path().join(".opencode").join("skills"),
            "deploy",
            "---\nname: deploy\ndescription: opencode project deploy\n---\nOpenCode body.",
        );
        write_skill(
            &project.path().join(".agents").join("skills"),
            "deploy",
            "---\nname: deploy\ndescription: agents project deploy\n---\nAgents body.",
        );
        write_skill(
            &home.path().join(".claude").join("skills"),
            "ship",
            "---\nname: ship\ndescription: claude user ship\n---\nClaude body.",
        );
        write_skill(
            &home.path().join(".config").join("opencode").join("skills"),
            "ship",
            "---\nname: ship\ndescription: opencode user ship\n---\nOpenCode body.",
        );
        write_skill(
            &home.path().join(".agents").join("skills"),
            "ship",
            "---\nname: ship\ndescription: agents user ship\n---\nAgents body.",
        );

        let catalog =
            skill_catalog_from_roots(project.path(), Some(home.path()), None, SkillBodyMode::Full);

        let deploys: Vec<_> = catalog
            .entries
            .iter()
            .filter(|entry| entry.name == "deploy")
            .collect();
        assert_eq!(deploys.len(), 1);
        assert_eq!(deploys[0].source, "agents-project");
        assert_eq!(deploys[0].description, "agents project deploy");

        let ships: Vec<_> = catalog
            .entries
            .iter()
            .filter(|entry| entry.name == "ship")
            .collect();
        assert_eq!(ships.len(), 1);
        assert_eq!(ships[0].source, "agents-user");
        assert_eq!(ships[0].description, "agents user ship");
    }

    #[test]
    fn distinct_names_all_survive_collapse() {
        let project = tempfile::tempdir().unwrap();
        let home = tempfile::tempdir().unwrap();
        write_skill(
            &project.path().join(".claude").join("skills"),
            "alpha",
            "First.",
        );
        write_skill(
            &home.path().join(".claude").join("skills"),
            "beta",
            "Second.",
        );
        let catalog =
            skill_catalog_from_roots(project.path(), Some(home.path()), None, SkillBodyMode::Full);
        assert_eq!(catalog.total, 2);
        assert!(catalog.entries.iter().any(|entry| entry.name == "alpha"));
        assert!(catalog.entries.iter().any(|entry| entry.name == "beta"));
    }

    fn write_skill(root: &Path, name: &str, body: &str) {
        let dir = root.join(name);
        fs::create_dir_all(&dir).unwrap();
        fs::write(dir.join("SKILL.md"), body).unwrap();
    }
}
