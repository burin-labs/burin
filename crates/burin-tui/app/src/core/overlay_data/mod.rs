use std::fs;
use std::path::{Path, PathBuf};

use burin_tui_util::paths::{find_repo_file, non_empty_env_path};
use burin_tui_util::text::first_line;

mod catalog;
mod channels;
mod feedback;
mod prompt_history;
mod review;
mod settings;
mod subagents;
mod support_report;
mod transcript;

pub use catalog::{
    prompt_catalog_pane, skill_catalog, skill_catalog_pane, CatalogPane, CatalogPaneRow,
    SkillCatalog, SkillCatalogEntry,
};
pub use channels::{channel_pane, ChannelPane, ChannelPaneRow};
pub(crate) use feedback::feedback_receipt;
pub use feedback::{append_feedback, feedback_pane, FeedbackContext, FeedbackPane};
pub use prompt_history::{
    prompt_history_search_results, PromptHistorySearchPane, PROMPT_HISTORY_SEARCH_RESULT_LIMIT,
};
pub use review::ReviewPane;
pub(crate) use review::{CancelledEditDisclosure, ReviewContentEdit, ReviewPatchDirection};
pub use settings::{
    SettingsFieldId, SettingsKind, SettingsPane, SettingsRuntimeView, SettingsSection,
    SettingsSurface,
};
pub use subagents::{
    apply_subagent_worker_update, subagent_handoff_from_value, subagent_pane,
    subagent_takeover_prompt, SubagentHandoffPane, SubagentNestedHandoffRow, SubagentPane,
    SubagentPaneRow, SubagentWorkerUpdate,
};
pub use support_report::{SupportReportField, SupportReportKey, SupportReportPane};
pub use transcript::{
    transcript_search_results, TranscriptSearchPane, TranscriptSearchResults, TranscriptSearchRow,
    TRANSCRIPT_SEARCH_RESULT_LIMIT,
};

const CHANGELOG_PREVIEW_LINES: usize = 12;

#[derive(Clone, Debug, Default)]
pub struct OverlayData {
    pub changelog_lines: Vec<String>,
    pub feedback: FeedbackPane,
    pub channels: ChannelPane,
    pub subagents: SubagentPane,
    pub prompts: CatalogPane,
    pub skills: CatalogPane,
    pub transcript_search: TranscriptSearchPane,
    pub prompt_history_search: PromptHistorySearchPane,
    pub review: ReviewPane,
    pub settings: SettingsPane,
    pub support_report: SupportReportPane,
}

pub fn load_changelog_preview(project_root: &str) -> Vec<String> {
    let mut lines = Vec::new();
    let fragments = changelog_fragment_lines(project_root);
    if !fragments.is_empty() {
        lines.push(burin_tui_util::localization::translate("Unreleased fragments:").to_string());
        lines.extend(fragments.into_iter().take(5));
        lines.push(String::new());
    }

    if let Some(path) = resolve_changelog_path(project_root) {
        lines.push(burin_tui_util::localized_format!(
            "Source: {}",
            path.display()
        ));
        if let Ok(raw) = fs::read_to_string(&path) {
            lines.extend(recent_changelog_lines(&raw));
        }
    }

    if lines.is_empty() {
        lines.push(
            burin_tui_util::localization::translate(
                "No bundled TUI changelog was found for this install.",
            )
            .to_string(),
        );
        lines.push(
            burin_tui_util::localization::translate(
                "In a checkout, expected crates/burin-tui/CHANGELOG.md.",
            )
            .to_string(),
        );
    }
    lines
}

fn resolve_changelog_path(project_root: &str) -> Option<PathBuf> {
    if let Some(path) = non_empty_env_path("BURIN_TUI_CHANGELOG") {
        if path.is_file() {
            return Some(path);
        }
    }
    let project_relative = Path::new(project_root)
        .join("crates")
        .join("burin-tui")
        .join("CHANGELOG.md");
    if project_relative.is_file() {
        return Some(normalize(project_relative));
    }
    for candidate in bundled_changelog_candidates() {
        if candidate.is_file() {
            return Some(normalize(candidate));
        }
    }
    find_repo_file("crates/burin-tui/CHANGELOG.md")
}

fn changelog_fragment_lines(project_root: &str) -> Vec<String> {
    let Some(dir) = resolve_changelog_fragments_dir(project_root) else {
        return Vec::new();
    };
    let Ok(entries) = fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut files = entries
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| {
            path.file_name()
                .and_then(|name| name.to_str())
                .map(fragment_file_name)
                .unwrap_or(false)
        })
        .collect::<Vec<_>>();
    files.sort();
    files
        .into_iter()
        .filter_map(|path| fs::read_to_string(path).ok())
        .flat_map(|raw| {
            raw.lines()
                .map(str::trim)
                .filter(|line| !line.is_empty())
                .map(ToString::to_string)
                .collect::<Vec<_>>()
        })
        .collect()
}

fn resolve_changelog_fragments_dir(project_root: &str) -> Option<PathBuf> {
    let project_relative = Path::new(project_root).join("changelog.d");
    if project_relative.is_dir() {
        return Some(normalize(project_relative));
    }
    find_repo_file("changelog.d/README.md").and_then(|path| path.parent().map(Path::to_path_buf))
}

fn fragment_file_name(name: &str) -> bool {
    name.ends_with(".added.md") || name.ends_with(".changed.md") || name.ends_with(".fixed.md")
}

fn recent_changelog_lines(raw: &str) -> Vec<String> {
    raw.lines()
        .map(str::trim)
        .filter(|line| {
            !line.is_empty() && !line.starts_with("<!--") && !line.starts_with("them in here")
        })
        .skip_while(|line| *line != "## Unreleased")
        .skip(1)
        .take(CHANGELOG_PREVIEW_LINES)
        .map(ToString::to_string)
        .collect()
}

fn bundled_changelog_candidates() -> Vec<PathBuf> {
    bundled_resource_candidates("CHANGELOG.md", "CHANGELOG.md")
}

fn bundled_resource_candidates(bin_rel: &str, share_rel: &str) -> Vec<PathBuf> {
    let mut candidates = Vec::new();
    if let Some(exe) = burin_tui_util::paths::current_exe_path() {
        if let Some(exe_dir) = exe.parent() {
            candidates.push(exe_dir.join(bin_rel));
            candidates.push(exe_dir.join("../share/burin").join(share_rel));
        }
    }
    candidates
}

fn normalize(path: PathBuf) -> PathBuf {
    path.canonicalize().unwrap_or(path)
}

fn one_line_preview(text: &str) -> String {
    let preview = first_line(text);
    const MAX_LEN: usize = 64;
    if preview.chars().count() <= MAX_LEN {
        return preview.to_string();
    }
    let mut truncated = preview.chars().take(MAX_LEN - 3).collect::<String>();
    truncated.push_str("...");
    truncated
}
