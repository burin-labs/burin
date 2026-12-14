//! Unified-diff preview extraction for file-mutating tool calls.
//!
//! The approval modal and transcript renderer both need the same immutable view
//! of a proposed write/edit. This module keeps that projection pure: callers
//! provide the raw tool input plus an optional workspace-file reader, and the
//! render crate turns recognizable edit shapes into a bounded unified diff.

use ratatui::style::{Modifier, Style};
use ratatui::text::{Line, Span};
use serde_json::{Map, Value};
use similar::{Algorithm, ChangeTag, TextDiff};

use crate::config::RenderConfig;

const MAX_DIFF_PREVIEW_LINES: usize = 240;

/// A bounded unified diff plus the stats used by one-line summaries.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct DiffPreview {
    /// Workspace-relative path when the input carries one, otherwise a stable
    /// label such as `"patch"`.
    pub path: String,
    /// Unified diff text, including file headers when generated locally.
    pub unified_diff: String,
    /// Added line count.
    pub additions: usize,
    /// Removed line count.
    pub deletions: usize,
}

impl DiffPreview {
    fn existing(path: impl Into<String>, unified_diff: String) -> Self {
        let (additions, deletions) = diff_stats(&unified_diff);
        Self {
            path: path.into(),
            unified_diff: limit_diff_lines(unified_diff),
            additions,
            deletions,
        }
    }
}

/// Build a diff preview for a file-mutating tool input.
///
/// `read_file` receives a workspace-relative path and may return the current
/// file body. Supplying it lets line-range edits render old-vs-new diffs before
/// approval; callers that only have raw tool JSON can pass `|_| None` and still
/// get previews for exact-patch/non-overwriting-create/unified-diff inputs.
pub fn diff_preview_for_tool_input<F>(
    tool_name: &str,
    raw_input: &Value,
    mut read_file: F,
) -> Option<DiffPreview>
where
    F: FnMut(&str) -> Option<String>,
{
    let normalized_name = tool_name.to_ascii_lowercase();
    if !is_file_mutating_tool(&normalized_name) {
        return None;
    }

    let obj = raw_input.as_object()?;
    diff_preview_for_object(&normalized_name, obj, None, &mut read_file)
}

fn diff_preview_for_object<F>(
    tool_name: &str,
    obj: &Map<String, Value>,
    fallback_path: Option<&str>,
    read_file: &mut F,
) -> Option<DiffPreview>
where
    F: FnMut(&str) -> Option<String>,
{
    let path = string_field(obj, &["path", "file"]).or(fallback_path);

    if let Some(raw_diff) = string_field(obj, &["unified_diff", "unifiedDiff", "diff", "patch"]) {
        if looks_like_unified_diff(raw_diff) {
            return Some(DiffPreview::existing(
                path.unwrap_or("patch"),
                raw_diff.to_string(),
            ));
        }
    }

    if let Some(ops) = obj.get("ops").and_then(Value::as_array) {
        return batch_preview(tool_name, ops, path, read_file);
    }

    let action = edit_action(tool_name, obj);
    preview_from_old_new(path, obj)
        .or_else(|| {
            preview_from_create_or_write(tool_name, action.as_deref(), path, obj, read_file)
        })
        .or_else(|| preview_from_line_edit(action.as_deref(), path, obj, read_file))
}

fn batch_preview<F>(
    tool_name: &str,
    ops: &[Value],
    fallback_path: Option<&str>,
    read_file: &mut F,
) -> Option<DiffPreview>
where
    F: FnMut(&str) -> Option<String>,
{
    let mut rendered = Vec::new();
    let mut additions = 0;
    let mut deletions = 0;

    for op in ops {
        let Some(op_obj) = op.as_object() else {
            continue;
        };
        let Some(preview) = diff_preview_for_object(tool_name, op_obj, fallback_path, read_file)
        else {
            continue;
        };
        additions += preview.additions;
        deletions += preview.deletions;
        rendered.push(preview.unified_diff);
    }

    if rendered.is_empty() {
        return None;
    }

    Some(DiffPreview {
        path: fallback_path.unwrap_or("batch edit").to_string(),
        unified_diff: limit_diff_lines(rendered.join("\n")),
        additions,
        deletions,
    })
}

fn preview_from_old_new(path: Option<&str>, obj: &Map<String, Value>) -> Option<DiffPreview> {
    let old = string_field(
        obj,
        &[
            "old_string",
            "old",
            "old_content",
            "current_content",
            "before",
        ],
    )?;
    let new = string_field(
        obj,
        &["new_string", "new", "new_content", "content", "after"],
    )?;
    generated_diff(path.unwrap_or("proposed change"), old, new, false)
}

fn preview_from_create_or_write<F>(
    tool_name: &str,
    action: Option<&str>,
    path: Option<&str>,
    obj: &Map<String, Value>,
    read_file: &mut F,
) -> Option<DiffPreview>
where
    F: FnMut(&str) -> Option<String>,
{
    let is_create = action == Some("create");
    let is_write = tool_name == "write" || tool_name.starts_with("write_");
    if !is_create && !is_write {
        return None;
    }
    let new = string_field(obj, &["content", "text", "body", "new_text", "new_string"])?;
    let path = path.unwrap_or("new file");
    let old = if is_write || bool_field(obj, "overwrite") {
        // An unavailable preimage cannot establish that this is a new file.
        Some(read_file(path)?)
    } else {
        None
    };
    generated_diff(path, old.as_deref().unwrap_or(""), new, old.is_none())
}

fn preview_from_line_edit<F>(
    action: Option<&str>,
    path: Option<&str>,
    obj: &Map<String, Value>,
    read_file: &mut F,
) -> Option<DiffPreview>
where
    F: FnMut(&str) -> Option<String>,
{
    let action = action?;
    if !matches!(
        action,
        "replace_range" | "insert_after" | "insert_before" | "delete_range"
    ) {
        return None;
    }
    let path = path?;
    let old = read_file(path)?;
    let range_start = int_field(obj, &["range_start", "start_line", "line", "start"])?;
    let range_end = int_field(obj, &["range_end", "end_line", "end"]).unwrap_or(range_start);
    let content = string_field(obj, &["content", "replacement", "body"]).unwrap_or("");
    if action != "delete_range" && content.is_empty() {
        return None;
    }
    let new = apply_line_edit(&old, action, range_start, range_end, content)?;
    generated_diff(path, &old, &new, false)
}

fn generated_diff(path: &str, old: &str, new: &str, new_file: bool) -> Option<DiffPreview> {
    if old == new {
        return None;
    }

    let diff = TextDiff::configure()
        .algorithm(Algorithm::Patience)
        .diff_lines(old, new);
    let old_label = if new_file {
        "/dev/null".to_string()
    } else {
        format!("a/{path}")
    };
    let new_label = format!("b/{path}");
    let unified_diff = diff
        .unified_diff()
        .header(&old_label, &new_label)
        .to_string();

    let mut additions = 0;
    let mut deletions = 0;
    for change in diff.iter_all_changes() {
        match change.tag() {
            ChangeTag::Delete => deletions += 1,
            ChangeTag::Insert => additions += 1,
            ChangeTag::Equal => {}
        }
    }

    Some(DiffPreview {
        path: path.to_string(),
        unified_diff: limit_diff_lines(unified_diff),
        additions,
        deletions,
    })
}

fn apply_line_edit(
    old: &str,
    action: &str,
    range_start: usize,
    range_end: usize,
    content: &str,
) -> Option<String> {
    if range_start == 0 {
        return None;
    }
    let (mut lines, final_newline) = split_lines(old);
    let content_lines = split_lines(content).0;
    let start = range_start.saturating_sub(1).min(lines.len());
    let end_inclusive = range_end.max(range_start).saturating_sub(1);
    let end = end_inclusive.saturating_add(1).min(lines.len());

    match action {
        "insert_after" => {
            let insert_at = range_start.min(lines.len());
            lines.splice(insert_at..insert_at, content_lines);
        }
        "insert_before" => {
            lines.splice(start..start, content_lines);
        }
        "replace_range" => {
            lines.splice(start..end, content_lines);
        }
        "delete_range" => {
            lines.drain(start..end);
        }
        _ => return None,
    }

    Some(join_lines(&lines, final_newline))
}

fn split_lines(text: &str) -> (Vec<String>, bool) {
    let final_newline = text.ends_with('\n');
    let body = if final_newline && !text.is_empty() {
        &text[..text.len() - 1]
    } else {
        text
    };
    if body.is_empty() {
        (Vec::new(), final_newline)
    } else {
        (
            body.split('\n').map(ToString::to_string).collect(),
            final_newline,
        )
    }
}

fn join_lines(lines: &[String], final_newline: bool) -> String {
    let mut out = lines.join("\n");
    if final_newline {
        out.push('\n');
    }
    out
}

fn edit_action(tool_name: &str, obj: &Map<String, Value>) -> Option<String> {
    string_field(obj, &["action", "op"])
        .map(|s| s.trim().to_ascii_lowercase())
        .filter(|s| !s.is_empty())
        .or_else(|| {
            if has_old_new_pair(obj) {
                Some("exact_patch".to_string())
            } else if has_line_edit_shape(obj) {
                Some("replace_range".to_string())
            } else if tool_name.starts_with("replace_") {
                Some(tool_name.to_string())
            } else {
                None
            }
        })
}

fn has_old_new_pair(obj: &Map<String, Value>) -> bool {
    string_field(
        obj,
        &[
            "old_string",
            "old",
            "old_content",
            "current_content",
            "before",
        ],
    )
    .is_some()
        && string_field(
            obj,
            &["new_string", "new", "new_content", "content", "after"],
        )
        .is_some()
}

fn has_line_edit_shape(obj: &Map<String, Value>) -> bool {
    int_field(obj, &["range_start", "start_line", "line", "start"]).is_some()
        && string_field(obj, &["content", "replacement", "body"]).is_some()
}

fn is_file_mutating_tool(tool_name: &str) -> bool {
    tool_name == "edit"
        || tool_name == "write"
        || tool_name == "patch"
        || tool_name == "delete"
        || tool_name.starts_with("write_")
        || tool_name.starts_with("replace_")
        || tool_name.contains("patch")
}

fn string_field<'a>(obj: &'a Map<String, Value>, keys: &[&str]) -> Option<&'a str> {
    for key in keys {
        if let Some(value) = obj.get(*key).and_then(Value::as_str) {
            return Some(value);
        }
    }
    None
}

fn bool_field(obj: &Map<String, Value>, key: &str) -> bool {
    obj.get(key).and_then(Value::as_bool).unwrap_or(false)
}

fn int_field(obj: &Map<String, Value>, keys: &[&str]) -> Option<usize> {
    for key in keys {
        let Some(value) = obj.get(*key) else {
            continue;
        };
        if let Some(n) = value.as_u64().and_then(|n| usize::try_from(n).ok()) {
            return Some(n);
        }
        if let Some(n) = value.as_i64().and_then(|n| usize::try_from(n).ok()) {
            return Some(n);
        }
    }
    None
}

pub(crate) fn looks_like_unified_diff(text: &str) -> bool {
    let mut saw_file_header = false;
    for line in text.lines().take(24) {
        if line.starts_with("@@") || line.starts_with("diff --git") {
            return true;
        }
        if line.starts_with("--- ") || line.starts_with("+++ ") {
            saw_file_header = true;
        } else if saw_file_header && (line.starts_with('+') || line.starts_with('-')) {
            return true;
        }
    }
    false
}

fn diff_stats(text: &str) -> (usize, usize) {
    let mut additions = 0;
    let mut deletions = 0;
    for line in text.lines() {
        if line.starts_with("+++") || line.starts_with("---") {
            continue;
        }
        if line.starts_with('+') {
            additions += 1;
        } else if line.starts_with('-') {
            deletions += 1;
        }
    }
    (additions, deletions)
}

/// The unified-diff metadata line marking a file that ends without a newline.
const NO_NEWLINE_MARKER: &str = "\\ No newline at end of file";

/// Hide the no-newline metadata line, and state a newline-only change in
/// words.
///
/// The marker is diff-format bookkeeping, not a change a reader can act on, so
/// it never renders. When it is the *only* thing that changed — every removed
/// line comes back as an identical added line — dropping it would leave a diff
/// that appears to change nothing, so the whole body becomes one plain
/// sentence instead.
fn resolve_no_newline_markers(text: String) -> String {
    if !text.contains(NO_NEWLINE_MARKER) {
        return text;
    }
    let mut added: Vec<&str> = Vec::new();
    let mut removed: Vec<&str> = Vec::new();
    let mut marked_side: Option<char> = None;
    let mut previous_change: Option<char> = None;
    let mut kept: Vec<&str> = Vec::new();
    for line in text.lines() {
        if line.trim_end() == NO_NEWLINE_MARKER {
            marked_side = marked_side.or(previous_change);
            continue;
        }
        if let Some(body) = line.strip_prefix('+').filter(|_| !line.starts_with("+++")) {
            added.push(body);
            previous_change = Some('+');
        } else if let Some(body) = line.strip_prefix('-').filter(|_| !line.starts_with("---")) {
            removed.push(body);
            previous_change = Some('-');
        } else {
            previous_change = None;
        }
        kept.push(line);
    }
    added.sort_unstable();
    removed.sort_unstable();
    if added == removed {
        // The newline itself is the entire change; say so instead of showing a
        // diff whose visible lines are identical on both sides.
        return match marked_side {
            Some('+') => {
                burin_tui_util::localization::translate("removed trailing newline").to_string()
            }
            _ => burin_tui_util::localization::translate("added missing trailing newline")
                .to_string(),
        };
    }
    kept.join("\n")
}

fn limit_diff_lines(text: String) -> String {
    let text = resolve_no_newline_markers(text);
    let lines: Vec<&str> = text.lines().collect();
    if lines.len() <= MAX_DIFF_PREVIEW_LINES {
        return text;
    }
    let hidden = lines.len() - MAX_DIFF_PREVIEW_LINES;
    let mut limited = lines[..MAX_DIFF_PREVIEW_LINES].join("\n");
    let overflow = if hidden == 1 {
        burin_tui_util::localized_format!("\n... {hidden} more line", hidden = hidden)
    } else {
        burin_tui_util::localized_format!("\n... {hidden} more lines", hidden = hidden)
    };
    limited.push_str(&overflow);
    limited
}

/// Styled unified-diff line used by approval and tool-call previews.
pub(crate) fn styled_unified_diff_line(
    raw: &str,
    indent: &str,
    config: &RenderConfig,
) -> Line<'static> {
    let content = if raw.is_empty() { " " } else { raw };
    let style = if raw.starts_with("@@") {
        Style::default()
            .fg(config.palette.info)
            .add_modifier(Modifier::BOLD)
    } else if raw.starts_with("diff --git")
        || raw.starts_with("index ")
        || raw.starts_with("---")
        || raw.starts_with("+++")
    {
        Style::default()
            .fg(config.palette.accent)
            .add_modifier(Modifier::BOLD)
    } else if raw.starts_with('+') {
        Style::default().fg(config.palette.success)
    } else if raw.starts_with('-') {
        Style::default().fg(config.palette.danger)
    } else {
        Style::default().fg(config.palette.subtle)
    };
    let style = config
        .diff_line_emphasis(raw.chars().next().unwrap_or(' '))
        .map_or(style, |modifier| style.add_modifier(modifier));
    Line::from(Span::styled(format!("{indent}{content}"), style))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn exact_patch_generates_unified_diff() {
        let preview = diff_preview_for_tool_input(
            "edit",
            &json!({
                "path": "src/lib.rs",
                "old_string": "fn old() {}\n",
                "new_string": "fn new() {}\n"
            }),
            |_| None,
        )
        .expect("diff");

        assert!(preview.unified_diff.contains("--- a/src/lib.rs"));
        assert!(preview.unified_diff.contains("+++ b/src/lib.rs"));
        assert!(preview.unified_diff.contains("-fn old() {}"));
        assert!(preview.unified_diff.contains("+fn new() {}"));
        assert_eq!((preview.additions, preview.deletions), (1, 1));
    }

    #[test]
    fn line_range_edit_uses_current_file_reader() {
        let preview = diff_preview_for_tool_input(
            "edit",
            &json!({
                "action": "replace_range",
                "path": "src/lib.rs",
                "range_start": 2,
                "range_end": 2,
                "content": "    42"
            }),
            |path| (path == "src/lib.rs").then(|| "fn answer() {\n    0\n}\n".to_string()),
        )
        .expect("diff");

        assert!(preview.unified_diff.contains("-    0"));
        assert!(preview.unified_diff.contains("+    42"));
    }

    #[test]
    fn insert_before_generates_line_edit_preview() {
        let preview = diff_preview_for_tool_input(
            "edit",
            &json!({
                "action": "insert_before",
                "path": "src/timestamp.c",
                "range_start": 1,
                "content": "#define _POSIX_C_SOURCE 200809L"
            }),
            |path| (path == "src/timestamp.c").then(|| "#include <time.h>\n".to_string()),
        )
        .expect("diff");

        assert!(preview
            .unified_diff
            .contains("+#define _POSIX_C_SOURCE 200809L"));
        assert!(preview.unified_diff.contains(" #include <time.h>"));
        assert_eq!((preview.additions, preview.deletions), (1, 0));
    }

    #[test]
    fn non_mutating_tools_do_not_get_diff_previews() {
        assert!(
            diff_preview_for_tool_input("run", &json!({ "command": "cargo test" }), |_| None)
                .is_none()
        );
    }

    #[test]
    fn mono_preview_uses_reset_color_and_distinct_line_modifiers() {
        let config = RenderConfig::resolve_with_color_profile(
            false,
            "dark",
            burin_tui_state::AgentMode::default(),
            false,
            crate::termcaps::ColorProfile::Mono,
        );
        let added = styled_unified_diff_line("+new", "", &config);
        let removed = styled_unified_diff_line("-old", "", &config);

        assert_eq!(added.spans[0].style.fg, Some(ratatui::style::Color::Reset));
        assert!(added.spans[0].style.add_modifier.contains(Modifier::BOLD));
        assert_eq!(
            removed.spans[0].style.fg,
            Some(ratatui::style::Color::Reset)
        );
        assert!(removed.spans[0]
            .style
            .add_modifier
            .contains(Modifier::REVERSED));
    }

    #[test]
    fn no_newline_marker_is_hidden_beside_a_real_change() {
        let diff = concat!(
            "@@ -1,2 +1,2 @@\n",
            " context\n",
            "-fn old() {}\n",
            "\\ No newline at end of file\n",
            "+fn new() {}\n"
        );
        let rendered = resolve_no_newline_markers(diff.to_string());
        assert!(!rendered.contains("No newline"), "{rendered}");
        assert!(rendered.contains("-fn old() {}"), "{rendered}");
        assert!(rendered.contains("+fn new() {}"), "{rendered}");
    }

    #[test]
    fn newline_only_change_reads_as_a_plain_sentence() {
        let added = concat!(
            "@@ -1 +1 @@\n",
            "-fn main() {}\n",
            "\\ No newline at end of file\n",
            "+fn main() {}\n"
        );
        assert_eq!(
            resolve_no_newline_markers(added.to_string()),
            "added missing trailing newline"
        );

        let removed = concat!(
            "@@ -1 +1 @@\n",
            "-fn main() {}\n",
            "+fn main() {}\n",
            "\\ No newline at end of file\n"
        );
        assert_eq!(
            resolve_no_newline_markers(removed.to_string()),
            "removed trailing newline"
        );
    }

    #[test]
    fn a_diff_without_the_marker_is_untouched() {
        let diff = "@@ -1 +1 @@\n-old\n+new";
        assert_eq!(resolve_no_newline_markers(diff.to_string()), diff);
    }
}
