use burin_tui_util::paths::sorted_dir_paths;
use std::fs;
use std::path::{Path, PathBuf};

use burin_tui_util::{
    format::format_bytes, paths::resolve_pipelines_root, skill_catalog::one_line_preview,
    text::first_line,
};

pub use burin_tui_util::skill_catalog::{skill_catalog, SkillCatalog, SkillCatalogEntry};

use super::{normalize, one_line_preview as app_one_line_preview};

const PROMPT_FIRST_LINE_BYTES: usize = 512;

#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct CatalogPane {
    pub summary: Option<String>,
    pub total: usize,
    pub rows: Vec<CatalogPaneRow>,
    pub empty_message: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CatalogPaneRow {
    pub title: String,
    pub detail: String,
}

pub fn prompt_catalog_pane(project_root: &str) -> CatalogPane {
    let Some(root) = resolve_prompt_pipelines_root(project_root) else {
        return CatalogPane {
            empty_message: "No bundled prompt templates were found for this install.".to_string(),
            ..CatalogPane::default()
        };
    };
    prompt_catalog_pane_from_root(&root)
}

pub fn skill_catalog_pane(project_root: &str) -> CatalogPane {
    skill_catalog_pane_from_catalog(skill_catalog(project_root))
}

fn prompt_catalog_pane_from_root(root: &Path) -> CatalogPane {
    let mut entries = Vec::new();
    collect_prompt_entries(root, root, &mut entries);
    entries.sort_by(|(lhs_order, lhs), (rhs_order, rhs)| {
        lhs_order
            .cmp(rhs_order)
            .then_with(|| lhs.title.cmp(&rhs.title))
    });
    let rows = entries.into_iter().map(|(_, row)| row).collect::<Vec<_>>();
    CatalogPane {
        summary: Some(format!("Pipelines root: {}", root.display())),
        total: rows.len(),
        rows,
        empty_message: burin_tui_util::localization::translate(
            "No .harn.prompt files were found in the bundled pipeline tree.",
        )
        .to_string(),
    }
}

fn collect_prompt_entries(root: &Path, dir: &Path, entries: &mut Vec<(u8, CatalogPaneRow)>) {
    for path in sorted_dir_paths(dir) {
        let Some(name) = path.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        if name.starts_with('.') {
            continue;
        }
        let Ok(metadata) = fs::symlink_metadata(&path) else {
            continue;
        };
        if metadata.is_dir() {
            collect_prompt_entries(root, &path, entries);
            continue;
        }
        if !metadata.is_file() || !name.ends_with(".harn.prompt") {
            continue;
        }
        let Some(relative) = relative_slash_path(&path, root) else {
            continue;
        };
        let (group, order) = prompt_group(&relative);
        let first_line = read_first_line(&path, PROMPT_FIRST_LINE_BYTES).unwrap_or_default();
        let mut detail = format!("{group} | {}", format_bytes(metadata.len()));
        if !first_line.is_empty() {
            detail.push_str(" | ");
            detail.push_str(&app_one_line_preview(&first_line));
        }
        entries.push((
            order,
            CatalogPaneRow {
                title: relative,
                detail,
            },
        ));
    }
}

fn resolve_prompt_pipelines_root(project_root: &str) -> Option<PathBuf> {
    if let Some(root) = resolve_pipelines_root() {
        return Some(root);
    }
    let project_relative = Path::new(project_root)
        .join("Sources")
        .join("BurinCore")
        .join("Resources")
        .join("pipelines");
    if project_relative.join("mode").join("auto.harn").is_file() {
        return Some(normalize(project_relative));
    }
    None
}

fn prompt_group(relative: &str) -> (&'static str, u8) {
    let mut segments = relative.split('/');
    match (segments.next(), segments.next()) {
        (Some("mode"), _) => ("mode", 0),
        (Some("oneshot"), _) => ("oneshot", 1),
        (Some("partials"), Some("lang")) => ("partials/lang", 3),
        (Some("partials"), _) => ("partials", 2),
        (Some("evaluator"), _) => ("evaluator", 4),
        _ => ("other", 5),
    }
}

fn skill_catalog_pane_from_catalog(catalog: SkillCatalog) -> CatalogPane {
    let rows = catalog
        .entries
        .into_iter()
        .map(|entry| {
            let detail = skill_catalog_row_detail(&entry);
            CatalogPaneRow {
                title: entry.id,
                detail,
            }
        })
        .collect::<Vec<_>>();
    CatalogPane {
        summary: catalog.summary,
        total: catalog.total,
        rows,
        empty_message: catalog.empty_message,
    }
}

fn skill_catalog_row_detail(entry: &SkillCatalogEntry) -> String {
    let mut parts = vec![if entry.summary.is_empty() {
        "No summary in SKILL.md.".to_string()
    } else {
        one_line_preview(&entry.summary)
    }];
    if !entry.compatibility.is_empty() {
        parts.push(format!("compat: {}", entry.compatibility.join("/")));
    }
    if let Some(license) = &entry.license {
        parts.push(format!("license: {license}"));
    }
    if !entry.metadata.is_empty() {
        parts.push(format!("metadata: {}", entry.metadata.len()));
    }
    burin_tui_util::metadata_line::join_metadata(&parts)
}

fn relative_slash_path(path: &Path, root: &Path) -> Option<String> {
    let relative = path.strip_prefix(root).ok()?;
    Some(
        relative
            .components()
            .map(|component| component.as_os_str().to_string_lossy())
            .collect::<Vec<_>>()
            .join("/"),
    )
}

fn read_first_line(path: &Path, byte_limit: usize) -> Option<String> {
    let bytes = fs::read(path).ok()?;
    let clipped = &bytes[..bytes.len().min(byte_limit)];
    let text = String::from_utf8_lossy(clipped);
    Some(first_line(&text).to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prompt_catalog_groups_prompt_templates() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path();
        let mode = root.join("mode");
        let oneshot = root.join("oneshot");
        fs::create_dir_all(&mode).unwrap();
        fs::create_dir_all(&oneshot).unwrap();
        fs::write(mode.join("bootstrap.harn.prompt"), "Bootstrap prompt\nbody").unwrap();
        fs::write(oneshot.join("review.harn.prompt"), "Review prompt\nbody").unwrap();

        let pane = prompt_catalog_pane_from_root(root);

        assert_eq!(pane.total, 2);
        assert_eq!(pane.rows[0].title, "mode/bootstrap.harn.prompt");
        assert!(pane.rows[0].detail.contains("mode |"));
        assert!(pane.rows[0].detail.contains("Bootstrap prompt"));
        assert_eq!(pane.rows[1].title, "oneshot/review.harn.prompt");
    }
}
