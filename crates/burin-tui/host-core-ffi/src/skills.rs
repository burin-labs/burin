use std::path::PathBuf;

use burin_tui_util::skill_catalog::{discover_skill_catalog, SkillBodyMode, SkillCatalogRoots};

#[derive(uniffi::Record)]
pub struct SkillCatalogLocations {
    pub project: Option<String>,
    pub home: Option<String>,
    pub burin_home: Option<String>,
    pub bundled: Option<String>,
}

#[derive(Debug, uniffi::Error)]
pub enum SkillCatalogError {
    InvalidPath,
}

impl std::fmt::Display for SkillCatalogError {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str("Skill catalog contains a non-absolute skill path")
    }
}

impl std::error::Error for SkillCatalogError {}

#[uniffi::export]
pub fn discover_skills(
    locations: SkillCatalogLocations,
    include_body: bool,
) -> Result<String, SkillCatalogError> {
    let project = locations.project.map(PathBuf::from);
    let home = locations.home.map(PathBuf::from);
    let burin_home = locations.burin_home.map(PathBuf::from);
    let bundled = locations.bundled.map(PathBuf::from);
    let catalog = discover_skill_catalog(
        SkillCatalogRoots {
            project: project.as_deref(),
            home: home.as_deref(),
            burin_home: burin_home.as_deref(),
            bundled: bundled.as_deref(),
        },
        if include_body {
            SkillBodyMode::Full
        } else {
            SkillBodyMode::MetadataOnly
        },
    );
    serde_json::to_string(&catalog.entries).map_err(|_| SkillCatalogError::InvalidPath)
}

#[cfg(test)]
mod tests {
    use super::*;
    use burin_tui_protocol::{HostResponder, HostResponse};
    use burin_tui_util::test_env::EnvGuard;
    use serde_json::{json, Value};
    use std::{fs, path::Path};

    fn write(root: &Path, path: &str, contents: &str) {
        let path = root.join(path).join("SKILL.md");
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, contents).unwrap();
    }

    #[test]
    fn native_and_tui_catalogs_agree_on_collisions_malformed_skills_and_escapes() {
        let env = EnvGuard::new(&[
            "HOME",
            "USERPROFILE",
            "BURIN_HOME",
            "BURIN_WORKSPACE_AUTHORITY",
        ]);
        let dir = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(dir.path()).unwrap();
        let project = root.join("project");
        let home = root.join("home");
        let burin_home = root.join("custom-burin");
        let bundled = project.join("Sources/BurinCore/Resources/skills");
        env.set("HOME", &home);
        env.set("BURIN_HOME", &burin_home);
        for (scope, path, description) in [
            (&bundled, "deploy", "bundled"),
            (&burin_home, "skills/deploy", "user"),
            (&project, ".agents/skills/deploy", "project"),
            (&home, ".claude/skills/helper", "helper"),
        ] {
            let name = if description == "helper" {
                "helper"
            } else {
                "deploy"
            };
            write(scope, path, &format!("---\nname: {name}\ndescription: {description}\nmetadata: {{Some_Key: 3}}\ncategory: Web\n---\nBody from {description}."));
        }
        write(
            &project,
            ".claude/skills/deploy",
            "---\nname: [invalid\n---\nMalformed.",
        );
        write(
            &home,
            ".burin/skills/ignored",
            "Legacy BURIN_HOME fallback.",
        );
        #[cfg(unix)]
        {
            let escape = project.join(".agents/skills/leak");
            fs::create_dir_all(&escape).unwrap();
            fs::write(root.join("secret"), "secret-canary").unwrap();
            std::os::unix::fs::symlink(root.join("secret"), escape.join("SKILL.md")).unwrap();
            fs::create_dir_all(project.join(".codex")).unwrap();
            std::os::unix::fs::symlink(home.join(".claude/skills"), project.join(".codex/skills"))
                .unwrap();
        }
        burin_tui_util::workspace_trust::declare_trusted_for_run(&project.to_string_lossy());
        let native: Vec<Value> = serde_json::from_str(
            &discover_skills(
                SkillCatalogLocations {
                    project: Some(project.to_string_lossy().into()),
                    home: Some(home.to_string_lossy().into()),
                    burin_home: Some(burin_home.to_string_lossy().into()),
                    bundled: Some(bundled.to_string_lossy().into()),
                },
                true,
            )
            .unwrap(),
        )
        .unwrap();
        let HostResponse::Ok(tui) = burin_tui_host::BurinHostResponder::new(&project)
            .respond("host/call", &json!({"name": "project.skills", "args": {}}))
        else {
            panic!("TUI skill discovery must be reached");
        };
        let tui = tui.as_array().unwrap();
        assert_eq!(native.len(), 2);
        assert_eq!(tui.len(), native.len());
        for entry in &native {
            let other = tui.iter().find(|other| other["id"] == entry["id"]).unwrap();
            for field in ["id", "name", "source", "description", "body", "metadata"] {
                assert_eq!(entry[field], other[field], "{field}");
            }
            assert_eq!(entry["frontmatter"]["category"], "Web");
            assert!(entry["absolutePath"].as_str().unwrap().starts_with("file:"));
        }
        assert_eq!(native[0]["id"], "agents-project:deploy");
        assert_eq!(native[0]["description"], "project");
        assert_eq!(native[1]["id"], "claude-user:helper");
        assert!(!serde_json::to_string(&native)
            .unwrap()
            .contains("secret-canary"));
    }
}
