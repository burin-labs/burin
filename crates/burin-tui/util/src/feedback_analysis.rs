//! Read-only feedback-analysis target discovery.
//!
//! `/analyze-feedback` does not run an analyzer inside the TUI. It surfaces the
//! exact session artifacts and skill entry a follow-up agent needs, keeping the
//! corpus read-only and the analysis workflow reusable.

use crate::path_segment::is_safe_path_segment;
use std::path::{Path, PathBuf};

use crate::session_catalog::{canonical_session_store_path, conversations_dir};
use crate::skill_catalog::skill_catalog_metadata;

const SKILL_NAME: &str = "analyze-burin-feedback";

pub fn analysis_target_notice(
    project_root: &str,
    active_session_id: Option<&str>,
    args: &[String],
) -> Result<String, String> {
    let session_id = requested_session_id(active_session_id, args)?;
    if !is_safe_path_segment(&session_id) {
        return Err(localized_format!(
            "Invalid session id '{session_id}'. Use a single canonical session id.",
            session_id = session_id
        ));
    }

    let conversations = conversations_dir(project_root);
    let feedback = conversations.join(format!("{session_id}.feedback.jsonl"));
    let session_store = canonical_session_store_path(project_root);
    let events = Path::new(project_root).join(".harn").join("events.sqlite");
    let skill = find_analysis_skill(project_root);

    let mut lines = vec![
        localized_format!(
            "Feedback analysis target: {session_id}",
            session_id = session_id
        ),
        localized_format!("Project: {project_root}", project_root = project_root),
        crate::localization::translate("Artifacts:").to_string(),
        artifact_line(crate::localization::translate("feedback JSONL"), &feedback),
        artifact_line(
            crate::localization::translate("Harn session store"),
            &session_store,
        ),
        artifact_line(
            crate::localization::translate("Harn events SQLite"),
            &events,
        ),
    ];

    match skill {
        Some(path) => lines.push(localized_format!(
            "Skill: {} ({SKILL_NAME})",
            path.display(),
            SKILL_NAME = SKILL_NAME
        )),
        None => lines.push(localized_format!(
            "Skill: {SKILL_NAME} not found in project or user skill roots.",
            SKILL_NAME = SKILL_NAME
        )),
    }
    lines.push(
        crate::localization::translate("Use the analyze-burin-feedback skill against these paths; the command does not mutate the feedback corpus.")
            .to_string(),
    );
    Ok(lines.join("\n"))
}

fn requested_session_id(
    active_session_id: Option<&str>,
    args: &[String],
) -> Result<String, String> {
    match args {
        [] => active_session_id
            .map(str::trim)
            .filter(|id| !id.is_empty())
            .map(ToString::to_string)
            .ok_or_else(|| {
                crate::localization::translate("Usage: /analyze-feedback [session-id]").to_string()
            }),
        [value] if !value.starts_with('-') => Ok(value.trim().to_string()),
        [flag, value] if flag == "--session" || flag == "-s" => Ok(value.trim().to_string()),
        _ => {
            Err(crate::localization::translate("Usage: /analyze-feedback [session-id]").to_string())
        }
    }
}

fn artifact_line(label: &str, path: &Path) -> String {
    let status = std::fs::metadata(path)
        .map(|metadata| localized_format!("exists, {} bytes", metadata.len()))
        .unwrap_or_else(|_| crate::localization::translate("missing").to_string());
    format!("- {label}: {} ({status})", path.display())
}

fn find_analysis_skill(project_root: &str) -> Option<PathBuf> {
    skill_catalog_metadata(project_root)
        .entries
        .into_iter()
        .find(|entry| entry.name == SKILL_NAME)
        .map(|entry| entry.skill_file)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn notice_surfaces_session_artifacts_and_skill() {
        let _environment =
            crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
        let conversations = conversations_dir(&root.to_string_lossy());
        std::fs::create_dir_all(&conversations).unwrap();
        std::fs::write(conversations.join("sess-1.feedback.jsonl"), "{}\n").unwrap();
        let session_store = canonical_session_store_path(&root.to_string_lossy());
        std::fs::create_dir_all(session_store.parent().unwrap()).unwrap();
        std::fs::write(&session_store, "").unwrap();
        let skill = root
            .join(".claude")
            .join("skills")
            .join(SKILL_NAME)
            .join("SKILL.md");
        std::fs::create_dir_all(skill.parent().unwrap()).unwrap();
        std::fs::write(&skill, "# skill\n").unwrap();

        let notice =
            analysis_target_notice(&root.to_string_lossy(), Some("sess-1"), &[]).expect("notice");
        assert!(notice.contains("Feedback analysis target: sess-1"));
        assert!(notice.contains("sess-1.feedback.jsonl"));
        assert!(notice.contains("session-store.sqlite"));
        assert!(notice.contains(&skill.to_string_lossy().to_string()));
    }

    #[test]
    fn finds_project_opencode_analysis_skill() {
        let _environment =
            crate::test_env::EnvGuard::new(&[crate::workspace_authority::WORKSPACE_AUTHORITY_ENV]);
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        crate::workspace_trust::declare_trusted_for_run(&root.to_string_lossy());
        let skill = root
            .join(".opencode")
            .join("skills")
            .join(SKILL_NAME)
            .join("SKILL.md");
        std::fs::create_dir_all(skill.parent().unwrap()).unwrap();
        std::fs::write(&skill, "# skill\n").unwrap();

        let found = find_analysis_skill(&root.to_string_lossy()).expect("skill path");
        assert_eq!(found, skill);
    }

    #[test]
    fn rejects_unsafe_session_ids() {
        let err = analysis_target_notice("/tmp/project", None, &["../sess".to_string()])
            .expect_err("unsafe");
        assert!(err.contains("Invalid session id"));
    }
}
