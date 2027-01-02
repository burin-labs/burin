//! Typed `burin://handoff` link construction for TUI -> GUI session handoff.
//!
//! The macOS app owns URL dispatch and window launch. The Rust TUI stays a
//! non-blocking producer: it serializes the current project/session context
//! into the same handoff envelope the GUI already consumes and prints a link
//! the terminal can open.

use std::path::{Component, Path, PathBuf};

use anyhow::{anyhow, bail, Result};
use base64::{engine::general_purpose::URL_SAFE_NO_PAD, Engine as _};
use serde::{Deserialize, Serialize};
use time::{format_description::well_known::Rfc3339, OffsetDateTime};

pub const HANDOFF_KIND: &str = "ide_cross_repo_handoff";

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct GuiHandoffOptions {
    pub project_root: String,
    pub source_session_id: Option<String>,
    pub file: Option<String>,
    pub line: Option<u32>,
    pub column: Option<u32>,
    pub selection: Option<GuiHandoffSelection>,
    pub summary: Option<String>,
    pub created_at: OffsetDateTime,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuiHandoffSelection {
    pub start: GuiHandoffPosition,
    pub end: GuiHandoffPosition,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuiHandoffPosition {
    pub line: u32,
    pub column: u32,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuiHandoffEnvelope {
    pub kind: String,
    pub summary: String,
    pub files_touched: Vec<String>,
    pub evidence_refs: Vec<GuiHandoffEvidenceRef>,
    pub open_questions: Vec<String>,
    pub allowed_side_effects: Vec<String>,
    pub source_session_id: String,
    pub source_anchor: GuiHandoffWorkspaceAnchor,
    pub target_anchor: GuiHandoffWorkspaceAnchor,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub editor_location: Option<GuiHandoffEditorLocation>,
    pub created_at: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuiHandoffWorkspaceAnchor {
    pub primary: String,
    pub additional_roots: Vec<GuiHandoffMountedRoot>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuiHandoffMountedRoot {
    pub path: String,
    pub mount_mode: String,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuiHandoffEvidenceRef {
    pub kind: String,
    pub label: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub entry_id: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuiHandoffEditorLocation {
    pub file: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub line: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub column: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub selection: Option<GuiHandoffSelection>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct GuiHandoffResult {
    pub url: String,
    pub envelope: GuiHandoffEnvelope,
}

pub fn parse_gui_handoff_args(
    project_root: &str,
    source_session_id: Option<&str>,
    args: &[String],
) -> Result<GuiHandoffOptions> {
    let mut parser = GuiHandoffArgParser::new(args);
    parser.parse(project_root, source_session_id)
}

pub fn build_gui_handoff(options: GuiHandoffOptions) -> Result<GuiHandoffResult> {
    let project_root = canonical_project_root(&options.project_root)?;
    let file = match options.file.as_deref() {
        Some(raw) => Some(resolve_editor_file(&project_root, raw)?),
        None => None,
    };
    let selection = normalized_selection(options.selection, options.line, options.column)?;
    let editor_location = file.as_ref().map(|file| GuiHandoffEditorLocation {
        file: file.relative.clone(),
        line: options
            .line
            .or(selection.as_ref().map(|sel| sel.start.line)),
        column: options
            .column
            .or(selection.as_ref().map(|sel| sel.start.column)),
        selection,
    });
    let source_session_id = options
        .source_session_id
        .as_deref()
        .map(str::trim)
        .filter(|value| !value.is_empty())
        .unwrap_or("tui-session-unavailable")
        .to_string();
    let summary = options.summary.unwrap_or_else(|| {
        if let Some(file) = &file {
            format!(
                "Open {} from TUI session {} in Burin Code GUI.",
                file.relative, source_session_id
            )
        } else {
            format!("Open TUI session {source_session_id} in Burin Code GUI.")
        }
    });
    let primary = project_root.to_string_lossy().into_owned();
    let envelope = GuiHandoffEnvelope {
        kind: HANDOFF_KIND.to_string(),
        summary,
        files_touched: file
            .as_ref()
            .map(|file| vec![file.absolute.to_string_lossy().into_owned()])
            .unwrap_or_default(),
        evidence_refs: vec![GuiHandoffEvidenceRef {
            kind: "tui_session".to_string(),
            label: format!("TUI session {source_session_id}"),
            path: None,
            entry_id: Some(source_session_id.clone()),
        }],
        open_questions: Vec::new(),
        allowed_side_effects: vec![
            "read files".to_string(),
            "continue the current TUI session context".to_string(),
        ],
        source_session_id,
        source_anchor: GuiHandoffWorkspaceAnchor {
            primary: primary.clone(),
            additional_roots: Vec::new(),
        },
        target_anchor: GuiHandoffWorkspaceAnchor {
            primary,
            additional_roots: Vec::new(),
        },
        editor_location,
        created_at: options
            .created_at
            .replace_nanosecond(0)
            .map_err(|error| anyhow!("invalid handoff timestamp: {error}"))?
            .format(&Rfc3339)?,
    };
    let url = deep_link_url(&envelope)?;
    Ok(GuiHandoffResult { url, envelope })
}

pub fn deep_link_url(envelope: &GuiHandoffEnvelope) -> Result<String> {
    let data = serde_json::to_vec(envelope)?;
    let encoded = URL_SAFE_NO_PAD.encode(data);
    Ok(format!("burin://handoff/?envelope={encoded}"))
}

struct ResolvedEditorFile {
    absolute: PathBuf,
    relative: String,
}

struct GuiHandoffArgParser<'a> {
    args: &'a [String],
    index: usize,
    file: Option<String>,
    line: Option<u32>,
    column: Option<u32>,
    selection_start_line: Option<u32>,
    selection_start_column: Option<u32>,
    selection_end_line: Option<u32>,
    selection_end_column: Option<u32>,
    source_session_id: Option<String>,
    summary: Option<String>,
}

impl<'a> GuiHandoffArgParser<'a> {
    fn new(args: &'a [String]) -> Self {
        Self {
            args,
            index: 0,
            file: None,
            line: None,
            column: None,
            selection_start_line: None,
            selection_start_column: None,
            selection_end_line: None,
            selection_end_column: None,
            source_session_id: None,
            summary: None,
        }
    }

    fn parse(
        &mut self,
        project_root: &str,
        source_session_id: Option<&str>,
    ) -> Result<GuiHandoffOptions> {
        if self.args.first().map(String::as_str) == Some("open") {
            self.index = 1;
        }
        while self.index < self.args.len() {
            let arg = self.args[self.index].as_str();
            match arg {
                "--file" | "-f" => self.file = Some(self.value(arg)?),
                "--line" | "-l" => self.line = Some(parse_positive(arg, &self.value(arg)?)?),
                "--column" | "--col" | "-c" => {
                    self.column = Some(parse_positive(arg, &self.value(arg)?)?);
                }
                "--selection-start-line" | "--start-line" => {
                    self.selection_start_line = Some(parse_positive(arg, &self.value(arg)?)?);
                }
                "--selection-start-column" | "--start-column" | "--start-col" => {
                    self.selection_start_column = Some(parse_positive(arg, &self.value(arg)?)?);
                }
                "--selection-end-line" | "--end-line" => {
                    self.selection_end_line = Some(parse_positive(arg, &self.value(arg)?)?);
                }
                "--selection-end-column" | "--end-column" | "--end-col" => {
                    self.selection_end_column = Some(parse_positive(arg, &self.value(arg)?)?);
                }
                "--session" => self.source_session_id = Some(self.value(arg)?),
                "--summary" => self.summary = Some(self.value(arg)?),
                "--help" | "-h" => bail!(gui_handoff_usage()),
                other if other.starts_with('-') => bail!("unknown gui handoff flag: {other}"),
                positional => {
                    if self.file.is_some() {
                        bail!("unexpected extra gui handoff argument: {positional}");
                    }
                    self.file = Some(positional.to_string());
                    self.index += 1;
                }
            }
        }
        let selection = self.selection()?;
        Ok(GuiHandoffOptions {
            project_root: project_root.to_string(),
            source_session_id: self
                .source_session_id
                .clone()
                .or_else(|| source_session_id.map(ToString::to_string)),
            file: self.file.clone(),
            line: self.line,
            column: self.column,
            selection,
            summary: self.summary.clone(),
            created_at: OffsetDateTime::now_utc(),
        })
    }

    fn value(&mut self, flag: &str) -> Result<String> {
        self.index += 1;
        let value = self
            .args
            .get(self.index)
            .filter(|value| !value.starts_with('-'))
            .ok_or_else(|| anyhow!("{flag} requires a value"))?
            .clone();
        self.index += 1;
        Ok(value)
    }

    fn selection(&self) -> Result<Option<GuiHandoffSelection>> {
        let parts = [
            self.selection_start_line,
            self.selection_start_column,
            self.selection_end_line,
            self.selection_end_column,
        ];
        if parts.iter().all(Option::is_none) {
            return Ok(None);
        }
        let Some(start_line) = self.selection_start_line else {
            bail!("selection requires --selection-start-line");
        };
        let Some(start_column) = self.selection_start_column else {
            bail!("selection requires --selection-start-column");
        };
        let Some(end_line) = self.selection_end_line else {
            bail!("selection requires --selection-end-line");
        };
        let Some(end_column) = self.selection_end_column else {
            bail!("selection requires --selection-end-column");
        };
        Ok(Some(GuiHandoffSelection {
            start: GuiHandoffPosition {
                line: start_line,
                column: start_column,
            },
            end: GuiHandoffPosition {
                line: end_line,
                column: end_column,
            },
        }))
    }
}

fn gui_handoff_usage() -> String {
    "Usage: gui open [--file <path>|<path>] [--line <n>] [--column <n>] \
     [--selection-start-line <n> --selection-start-column <n> \
     --selection-end-line <n> --selection-end-column <n>] [--session <id>]"
        .to_string()
}

fn parse_positive(flag: &str, raw: &str) -> Result<u32> {
    let value = raw
        .parse::<u32>()
        .map_err(|_| anyhow!("{flag} requires a positive integer"))?;
    if value == 0 {
        bail!("{flag} requires a positive integer");
    }
    Ok(value)
}

fn normalized_selection(
    selection: Option<GuiHandoffSelection>,
    line: Option<u32>,
    column: Option<u32>,
) -> Result<Option<GuiHandoffSelection>> {
    if let Some(selection) = selection {
        return Ok(Some(selection));
    }
    let Some(line) = line else {
        return Ok(None);
    };
    Ok(Some(GuiHandoffSelection {
        start: GuiHandoffPosition {
            line,
            column: column.unwrap_or(1),
        },
        end: GuiHandoffPosition {
            line,
            column: column.unwrap_or(1),
        },
    }))
}

fn canonical_project_root(project_root: &str) -> Result<PathBuf> {
    let path = Path::new(project_root);
    let canonical = std::fs::canonicalize(path)
        .map_err(|error| anyhow!("could not resolve project root {project_root}: {error}"))?;
    if !canonical.is_dir() {
        bail!("project root is not a directory: {}", canonical.display());
    }
    Ok(canonical)
}

fn resolve_editor_file(project_root: &Path, raw: &str) -> Result<ResolvedEditorFile> {
    let raw_path = Path::new(raw);
    let candidate = if raw_path.is_absolute() {
        raw_path.to_path_buf()
    } else {
        project_root.join(raw_path)
    };
    let absolute = std::fs::canonicalize(&candidate).map_err(|error| {
        anyhow!(
            "could not resolve handoff file {}: {error}",
            candidate.display()
        )
    })?;
    if !absolute.is_file() {
        bail!("handoff file is not a regular file: {}", absolute.display());
    }
    if !is_within(&absolute, project_root) {
        bail!(
            "handoff file must be inside the project root: {}",
            absolute.display()
        );
    }
    let relative = absolute
        .strip_prefix(project_root)
        .map_err(|_| anyhow!("handoff file must be inside the project root"))?;
    let relative = relative_path_string(relative);
    Ok(ResolvedEditorFile { absolute, relative })
}

fn is_within(path: &Path, root: &Path) -> bool {
    path == root || path.starts_with(root)
}

fn relative_path_string(path: &Path) -> String {
    path.components()
        .filter_map(|component| match component {
            Component::Normal(value) => Some(value.to_string_lossy().into_owned()),
            _ => None,
        })
        .collect::<Vec<_>>()
        .join("/")
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_project(label: &str) -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix(&format!("burin-gui-handoff-{label}-"))
            .tempdir()
            .expect("tempdir")
    }

    fn fixed_time() -> OffsetDateTime {
        OffsetDateTime::from_unix_timestamp(1_777_000_000).expect("timestamp")
    }

    #[test]
    fn builds_handoff_link_with_editor_location_and_selection() {
        let project = temp_project("location");
        let src = project.path().join("src");
        std::fs::create_dir_all(&src).expect("src dir");
        std::fs::write(src.join("main.rs"), "fn main() {}\nprintln!();\n").expect("file");
        let args = vec![
            "open".to_string(),
            "--file".to_string(),
            "src/main.rs".to_string(),
            "--line".to_string(),
            "2".to_string(),
            "--column".to_string(),
            "5".to_string(),
            "--selection-start-line".to_string(),
            "2".to_string(),
            "--selection-start-column".to_string(),
            "5".to_string(),
            "--selection-end-line".to_string(),
            "2".to_string(),
            "--selection-end-column".to_string(),
            "12".to_string(),
        ];
        let mut options = parse_gui_handoff_args(
            project.path().to_str().expect("utf8"),
            Some("sess-1"),
            &args,
        )
        .expect("parse");
        options.created_at = fixed_time();

        let result = build_gui_handoff(options).expect("handoff");

        assert!(result.url.starts_with("burin://handoff/?envelope="));
        assert_eq!(result.envelope.source_session_id, "sess-1");
        assert_eq!(result.envelope.files_touched.len(), 1);
        let location = result
            .envelope
            .editor_location
            .as_ref()
            .expect("editor location");
        assert_eq!(location.file, "src/main.rs");
        assert_eq!(location.line, Some(2));
        assert_eq!(location.column, Some(5));
        assert_eq!(
            location.selection.as_ref().expect("selection").end,
            GuiHandoffPosition {
                line: 2,
                column: 12,
            }
        );
        assert_eq!(result.envelope.created_at, "2026-04-24T03:06:40Z");
    }

    /// The Mac app's `TaskLinkTests` follows this same link.
    #[test]
    fn makes_the_link_the_mac_app_is_tested_with() {
        let project = temp_project("mac-app");
        let summary = format!(
            "Finish the parser.\n\n- keep \"quotes\", tabs\tand accents: é\n{}\nThe last line.",
            "word ".repeat(800)
        );
        let args = vec!["--summary".to_string(), summary];
        let mut options = parse_gui_handoff_args(
            project.path().to_str().expect("utf8"),
            Some("sess-1"),
            &args,
        )
        .expect("parse");
        options.created_at = fixed_time();
        let mut envelope = build_gui_handoff(options).expect("handoff").envelope;
        envelope.source_anchor.primary = "/PROJECT".to_string();
        envelope.target_anchor.primary = "/PROJECT".to_string();

        let fixture = include_str!("../../../../Tests/Fixtures/handoff-link-from-terminal.txt");
        assert_eq!(deep_link_url(&envelope).expect("link"), fixture.trim());
    }

    #[test]
    fn rejects_editor_files_outside_project_root() {
        let project = temp_project("escape");
        let outside = temp_project("outside");
        let file = outside.path().join("main.rs");
        std::fs::write(&file, "fn main() {}\n").expect("file");
        let args = vec!["open".to_string(), file.to_string_lossy().into_owned()];
        let options = parse_gui_handoff_args(project.path().to_str().unwrap(), Some("sess"), &args)
            .expect("parse");

        let error = build_gui_handoff(options).expect_err("outside file rejected");

        assert!(error.to_string().contains("inside the project root"));
    }
}
