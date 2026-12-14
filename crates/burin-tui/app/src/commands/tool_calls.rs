//! Tool-call surface helpers for `/copy`, `/expand`, `/peek`, `/restore`,
//! `/show-paste`:
//! resolving timeline entries by id/index/name, rendering expand/peek notices,
//! copying output (inline, secret, or spooled-on-disk) to the system clipboard,
//! opening spooled output, and the paste-chip preview. Also hosts the shared
//! ANSI-stripping and line-limiting utilities these surfaces rely on.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Mutex, OnceLock};

use burin_tui_render::PasteChip;
use burin_tui_state::{Message, MessageRole, TimelineStore, ToolCallEntry};
use burin_tui_util::format::format_bytes;
use burin_tui_util::text::strip_ansi;

mod actions;
pub(super) use actions::run;

const EXPAND_SPOOL_DISPLAY_CAP_BYTES: u64 = 256 * 1024;
const PEEK_SUMMARY_MAX_LINES: usize = 48;
const PASTE_PREVIEW_MAX_CHARS: usize = 1_200;
const PASTE_PREVIEW_MAX_LINES: usize = 40;
static PROCESS_CLIPBOARD: OnceLock<Mutex<Option<arboard::Clipboard>>> = OnceLock::new();

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) enum ToolCallTargetKind {
    Any,
    Expandable,
    Diff,
    Spooled,
}

fn recent_tool_calls(timeline: &TimelineStore) -> Vec<&ToolCallEntry> {
    timeline.tool_calls().collect()
}

fn tool_call_matches_kind(entry: &ToolCallEntry, kind: ToolCallTargetKind) -> bool {
    match kind {
        ToolCallTargetKind::Any => true,
        ToolCallTargetKind::Expandable => tool_call_expandable(entry),
        ToolCallTargetKind::Diff => entry
            .detail_preview
            .as_deref()
            .is_some_and(|detail| !detail.trim().is_empty()),
        ToolCallTargetKind::Spooled => entry.output_spool.is_some(),
    }
}

fn tool_call_expandable(entry: &ToolCallEntry) -> bool {
    entry
        .output_preview
        .as_deref()
        .is_some_and(|output| !output.trim().is_empty())
        || entry
            .detail_preview
            .as_deref()
            .is_some_and(|detail| !detail.trim().is_empty())
        || entry.output_spool.is_some()
}

fn latest_tool_call(timeline: &TimelineStore, kind: ToolCallTargetKind) -> Option<&ToolCallEntry> {
    recent_tool_calls(timeline)
        .into_iter()
        .rev()
        .find(|entry| tool_call_matches_kind(entry, kind))
}

pub(super) fn resolve_tool_call<'a>(
    timeline: &'a TimelineStore,
    raw_target: Option<&str>,
    kind: ToolCallTargetKind,
) -> Option<&'a ToolCallEntry> {
    let target = normalized_latest_target(raw_target);
    let Some(target) = target else {
        return latest_tool_call(timeline, kind);
    };

    let calls = recent_tool_calls(timeline);
    if let Some(exact) = calls
        .iter()
        .copied()
        .find(|entry| entry.id == target && tool_call_matches_kind(entry, kind))
    {
        return Some(exact);
    }
    if let Ok(n) = target.parse::<usize>() {
        if n > 0 {
            let index = calls.len().checked_sub(n)?;
            let entry = calls.get(index).copied()?;
            if tool_call_matches_kind(entry, kind) {
                return Some(entry);
            }
        }
    }
    calls
        .into_iter()
        .rev()
        .find(|entry| entry.name == target && tool_call_matches_kind(entry, kind))
}

fn tool_call_label(entry: &ToolCallEntry) -> String {
    if let Some(input) = entry
        .input_preview
        .as_deref()
        .filter(|input| !input.is_empty())
    {
        format!("{} {}", entry.name, input)
    } else {
        entry.name.clone()
    }
}

pub(super) fn tool_call_list_notice(timeline: &TimelineStore) -> String {
    let calls = recent_tool_calls(timeline)
        .into_iter()
        .filter(|entry| tool_call_expandable(entry))
        .rev()
        .take(8)
        .map(|entry| format!("{} ({})", tool_call_label(entry), entry.id))
        .collect::<Vec<_>>();
    if calls.is_empty() {
        burin_tui_util::localization::translate("No tool call output to expand yet.").to_string()
    } else {
        burin_tui_util::localized_format!(
            "Tool calls with stored output: {}. Use /expand latest or /expand <id|index|name>.",
            calls.join("; ")
        )
    }
}

pub(super) fn expanded_tool_call_notice(
    project_root: &str,
    entry: &ToolCallEntry,
) -> Result<String, String> {
    let mut sections = vec![burin_tui_util::localized_format!(
        "Tool call {} ({})",
        tool_call_label(entry),
        entry.id
    )];
    if let Some(input) = entry
        .input_preview
        .as_deref()
        .filter(|input| !input.is_empty())
    {
        sections.push(burin_tui_util::localized_format!(
            "input:\n{input}",
            input = input
        ));
    }
    if let Some(detail) = entry
        .detail_preview
        .as_deref()
        .filter(|detail| !detail.trim().is_empty())
    {
        sections.push(burin_tui_util::localized_format!(
            "diff:\n{detail}",
            detail = detail
        ));
    }
    if let Some(output) = entry
        .output_preview
        .as_deref()
        .filter(|output| !output.trim().is_empty())
    {
        sections.push(burin_tui_util::localized_format!(
            "output preview:\n{output}",
            output = output
        ));
    }
    if let Some(spool) = entry.output_spool.as_ref() {
        let path = resolve_spool_path(project_root, &spool.path);
        let metadata = std::fs::metadata(&path).map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not read saved output {}: {error}",
                path.display(),
                error = error
            )
        })?;
        let body = if metadata.len() <= EXPAND_SPOOL_DISPLAY_CAP_BYTES {
            Some(std::fs::read_to_string(&path).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Could not read saved output {}: {error}",
                    path.display(),
                    error = error
                )
            })?)
        } else {
            None
        };
        let spool_header = burin_tui_util::localized_format!(
            "full output saved to {} ({} lines, {})",
            spool.path,
            spool.line_count,
            format_bytes(spool.byte_len as u64)
        );
        sections.push(match body {
            Some(body) if !body.is_empty() => format!("{spool_header}\n{body}"),
            _ => burin_tui_util::localized_format!("{spool_header}\nFull output is kept on disk because it is too large to inline. Use /expand open {} to open it or /copy {} to copy it.",
                entry.id, entry.id, spool_header = spool_header),
        });
    }
    if sections.len() == 1 {
        return Ok(burin_tui_util::localized_format!(
            "No stored output or diff preview for {}.",
            tool_call_label(entry)
        ));
    }
    Ok(sections.join("\n\n"))
}

pub(super) fn peek_tool_call_notice(entry: &ToolCallEntry, full: bool) -> String {
    let Some(detail) = entry
        .detail_preview
        .as_deref()
        .filter(|detail| !detail.trim().is_empty())
    else {
        return burin_tui_util::localized_format!(
            "{} has no diff preview - try /expand.",
            tool_call_label(entry)
        );
    };
    let body = if full {
        detail.to_string()
    } else {
        limit_lines(detail, PEEK_SUMMARY_MAX_LINES)
    };
    let hint = if full {
        burin_tui_util::localization::translate("full diff")
    } else {
        burin_tui_util::localization::translate("diff preview")
    };
    burin_tui_util::localized_format!(
        "Peeking {hint} for {}:\n{body}",
        tool_call_label(entry),
        body = body,
        hint = hint
    )
}

/// Spool the resident unified diff for `entry` under `.burin/tool-diffs/` and
/// open it in the user's pager/opener (the same `open_file_path` seam
/// `/expand open` and `/show-paste` use). This is the `/peek` pager handoff for
/// very large diffs: the bounded inline peek stays pinned in the transcript,
/// while the full diff opens in `$PAGER`.
pub(super) fn open_peeked_diff_in_pager(
    project_root: &str,
    entry: &ToolCallEntry,
) -> Result<String, String> {
    let Some(detail) = entry
        .detail_preview
        .as_deref()
        .filter(|detail| !detail.trim().is_empty())
    else {
        return Err(burin_tui_util::localized_format!(
            "{} has no diff preview to peek.",
            tool_call_label(entry)
        ));
    };
    let body = strip_ansi(detail);
    let spool_path = spool_diff_text(project_root, &entry.id, &body).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not save diff for {}: {error}",
            entry.id,
            error = error
        )
    })?;
    let path = resolve_spool_path(project_root, &spool_path);
    if open_file_path(&path) {
        Ok(burin_tui_util::localized_format!(
            "opened the {} diff ({}) in your pager: {spool_path}",
            tool_call_label(entry),
            format_bytes(body.len() as u64),
            spool_path = spool_path
        ))
    } else {
        Err(burin_tui_util::localized_format!("Saved the {} diff to {spool_path}, but no opener succeeded (set $BURIN_TUI_OPEN_COMMAND).",
            tool_call_label(entry), spool_path = spool_path))
    }
}

/// Write a tool-call diff to a fresh `.burin/tool-diffs/<stem>.diff` and return
/// the project-relative path. Mirrors the composer-paste spool layout.
fn spool_diff_text(project_root: &str, id: &str, body: &str) -> std::io::Result<String> {
    use std::io::Write;
    let dir = burin_tui_util::burin_dir::ensure_project_burin_subdir(project_root, "tool-diffs")?;
    let stem = safe_diff_stem(id);
    for suffix in 0..1000 {
        let filename = if suffix == 0 {
            format!("{stem}.diff")
        } else {
            format!("{stem}-{suffix}.diff")
        };
        let path = dir.join(&filename);
        let mut file = match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
        {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        };
        file.write_all(body.as_bytes())?;
        return Ok(format!(".burin/tool-diffs/{filename}"));
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "could not choose a unique tool-diff filename",
    ))
}

/// Sanitize a tool-call id into a filesystem-safe spool stem (`diff-<id>`).
fn safe_diff_stem(id: &str) -> String {
    let stem: String = id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .take(80)
        .collect();
    if stem.is_empty() {
        "diff".to_string()
    } else {
        format!("diff-{stem}")
    }
}

pub(super) struct ToolCallCopyOutcome {
    pub(super) bytes: usize,
    pub(super) spooled_path: Option<String>,
}

pub(super) fn copy_tool_call_to_clipboard(
    project_root: &str,
    entry: &ToolCallEntry,
) -> Result<ToolCallCopyOutcome, String> {
    if let Some(spool) = entry.output_spool.as_ref() {
        let path = resolve_spool_path(project_root, &spool.path);
        let bytes = copy_file_to_clipboard(&path)?;
        return Ok(ToolCallCopyOutcome {
            bytes,
            spooled_path: Some(spool.path.clone()),
        });
    }
    let Some(text) = tool_call_copy_text(entry) else {
        return Err(burin_tui_util::localized_format!(
            "No stored output for {}.",
            tool_call_label(entry)
        ));
    };
    let bytes = copy_text_to_clipboard(&text)?;
    Ok(ToolCallCopyOutcome {
        bytes,
        spooled_path: None,
    })
}

pub(crate) struct MessageCopyOutcome {
    pub(crate) bytes: usize,
    pub(crate) message_id: String,
}

pub(crate) fn copy_message_to_clipboard(
    timeline: &TimelineStore,
    role: MessageRole,
    raw_target: Option<&str>,
) -> Result<MessageCopyOutcome, String> {
    let target = normalized_latest_target(raw_target);
    let Some(message) = resolve_role_message(timeline, role, raw_target) else {
        let label = role_label(role);
        if recent_messages_with_role(timeline, role).is_empty() {
            return Err(burin_tui_util::localized_format!(
                "No {label} message to copy yet.",
                label = label
            ));
        }
        return Err(burin_tui_util::localized_format!(
            "No {label} message found for {}.",
            target.unwrap_or("latest"),
            label = label
        ));
    };
    let bytes = copy_text_to_clipboard(&message.text)?;
    Ok(MessageCopyOutcome {
        bytes,
        message_id: message.id.clone(),
    })
}

pub(crate) fn copy_assistant_message_to_clipboard(
    timeline: &TimelineStore,
    raw_target: Option<&str>,
) -> Result<MessageCopyOutcome, String> {
    copy_message_to_clipboard(timeline, MessageRole::Assistant, raw_target)
}

/// Write the whole transcript to a temporary markdown file and hand it to the
/// platform's viewer.
///
/// This is the read-only half of the editor story, and it is deliberately not
/// the blocking round-trip the composer uses. Nothing is read back, so an edit
/// to the exported file is discarded; the file is a copy of what happened, not
/// a document the session owns. The export runs at the full density so the
/// handed-off file answers what the agent did, whatever the reader happens to
/// be looking at on screen.
pub(crate) fn open_transcript_in_editor(timeline: &TimelineStore) -> Result<PathBuf, String> {
    let markdown = burin_tui_state::transcript_markdown(
        timeline.iter(),
        burin_tui_state::TranscriptDensity::Full,
    );
    if markdown.trim().is_empty() {
        return Err(
            burin_tui_util::localization::translate("No transcript to open yet.").to_string(),
        );
    }
    let dir = std::env::temp_dir().join("burin-transcripts");
    std::fs::create_dir_all(&dir).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not create {}: {error}",
            dir.display(),
            error = error
        )
    })?;
    let path = dir.join(format!(
        "transcript-{}.md",
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|since| since.as_millis())
            .unwrap_or_default()
    ));
    std::fs::write(&path, markdown).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not write {}: {error}",
            path.display(),
            error = error
        )
    })?;
    if !open_file_path(&path) {
        return Err(burin_tui_util::localized_format!(
            "Wrote {} but no handler opened it. Set BURIN_TUI_OPEN_COMMAND to choose one.",
            path.display()
        ));
    }
    Ok(path)
}

pub(crate) struct TranscriptCopyOutcome {
    pub(crate) bytes: usize,
    pub(crate) message_count: usize,
}

/// Copy the whole role-labeled conversation transcript (user, assistant, and
/// system bubbles, in order) to the clipboard. This is the richest `/copy`
/// selection: it grabs the entire conversation instead of a single bubble.
pub(crate) fn copy_transcript_to_clipboard(
    timeline: &TimelineStore,
) -> Result<TranscriptCopyOutcome, String> {
    // One renderer for the exported transcript, shared with the editor
    // hand-off. The previous version walked `messages()` and silently dropped
    // every tool call, notice, and heading, so a copied "transcript" could not
    // say what the agent did.
    let markdown = burin_tui_state::transcript_markdown(
        timeline.iter(),
        burin_tui_state::TranscriptDensity::Full,
    );
    if markdown.trim().is_empty() {
        return Err(
            burin_tui_util::localization::translate("No conversation to copy yet.").to_string(),
        );
    }
    let message_count = timeline
        .messages()
        .filter(|message| !message.text.trim().is_empty())
        .count();
    let bytes = copy_text_to_clipboard(&markdown)?;
    Ok(TranscriptCopyOutcome {
        bytes,
        message_count,
    })
}

pub(crate) struct CodeCopyOutcome {
    pub(crate) bytes: usize,
    pub(crate) message_id: String,
    pub(crate) total_blocks: usize,
}

/// Copy fenced code block(s) from the latest assistant message. With no
/// `selector`, every block is concatenated; a 1-indexed `selector` copies a
/// single block. Common shape: "grab the code the assistant just wrote".
pub(crate) fn copy_code_blocks_to_clipboard(
    timeline: &TimelineStore,
    selector: Option<usize>,
) -> Result<CodeCopyOutcome, String> {
    let Some(message) = recent_assistant_messages(timeline).into_iter().next_back() else {
        return Err(burin_tui_util::localization::translate(
            "No assistant message to copy code from yet.",
        )
        .to_string());
    };
    let blocks = extract_code_blocks(&message.text);
    if blocks.is_empty() {
        return Err(burin_tui_util::localized_format!(
            "No fenced code block in assistant message {}.",
            message.id
        ));
    }
    let body = match selector {
        Some(n) => n
            .checked_sub(1)
            .and_then(|index| blocks.get(index))
            .cloned()
            .ok_or_else(|| {
                burin_tui_util::localized_format!(
                    "Assistant message {} contains {} code blocks; block {n} is out of range.",
                    message.id,
                    blocks.len(),
                    n = n
                )
            })?,
        None => blocks.join("\n\n"),
    };
    let total_blocks = blocks.len();
    let bytes = copy_text_to_clipboard(&body)?;
    Ok(CodeCopyOutcome {
        bytes,
        message_id: message.id.clone(),
        total_blocks,
    })
}

/// Extract the bodies of fenced code blocks (` ``` ` or `~~~`) from markdown,
/// dropping the fence lines and language tags. An unterminated trailing fence
/// is still captured (a model occasionally streams a block without closing it).
fn extract_code_blocks(text: &str) -> Vec<String> {
    let mut blocks: Vec<String> = Vec::new();
    let mut open: Option<(char, usize)> = None;
    let mut buf: Vec<&str> = Vec::new();
    for line in text.lines() {
        let marker = fence_marker(line.trim_start());
        match open {
            None => {
                if let Some(fence) = marker {
                    open = Some(fence);
                    buf.clear();
                }
            }
            Some((open_ch, open_len)) => {
                let closes = matches!(marker, Some((ch, len)) if ch == open_ch && len >= open_len);
                if closes {
                    blocks.push(buf.join("\n"));
                    buf.clear();
                    open = None;
                } else {
                    buf.push(line);
                }
            }
        }
    }
    if open.is_some() && !buf.is_empty() {
        blocks.push(buf.join("\n"));
    }
    blocks
}

/// A markdown code-fence marker: a line that opens with at least three of the
/// same fence character (backtick or tilde). Returns the fence char and length.
fn fence_marker(trimmed: &str) -> Option<(char, usize)> {
    let ch = trimmed.chars().next()?;
    if ch != '`' && ch != '~' {
        return None;
    }
    let len = trimmed.chars().take_while(|&c| c == ch).count();
    (len >= 3).then_some((ch, len))
}

/// Parse a `/copy code` block selector: an optional `#`-prefixed positive
/// integer (`#2` or `2`). Returns `None` for anything that is not a 1-based
/// block number so the caller can reject it loudly.
pub(super) fn parse_block_selector(raw: &str) -> Option<usize> {
    raw.trim()
        .trim_start_matches('#')
        .parse::<usize>()
        .ok()
        .filter(|&n| n > 0)
}

pub(super) fn open_spooled_tool_output(
    project_root: &str,
    entry: &ToolCallEntry,
) -> Result<String, String> {
    let Some(spool) = entry.output_spool.as_ref() else {
        return Err(burin_tui_util::localized_format!(
            "{} has no saved output to open.",
            tool_call_label(entry)
        ));
    };
    let path = resolve_spool_path(project_root, &spool.path);
    let metadata = std::fs::metadata(&path).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not read saved output {}: {error}",
            path.display(),
            error = error
        )
    })?;
    if metadata.len() == 0 {
        return Err(burin_tui_util::localized_format!(
            "Saved output {} is empty.",
            path.display()
        ));
    }
    if open_file_path(&path) {
        Ok(burin_tui_util::localized_format!(
            "opened saved output {} ({})",
            spool.path,
            format_bytes(spool.byte_len as u64)
        ))
    } else {
        Err(burin_tui_util::localized_format!(
            "Failed to open saved output {}.",
            path.display()
        ))
    }
}

fn tool_call_copy_text(entry: &ToolCallEntry) -> Option<String> {
    entry
        .output_preview
        .as_deref()
        .filter(|output| !output.trim().is_empty())
        .or_else(|| {
            entry
                .detail_preview
                .as_deref()
                .filter(|detail| !detail.trim().is_empty())
        })
        .map(strip_ansi)
}

fn role_label(role: MessageRole) -> &'static str {
    match role {
        MessageRole::User => burin_tui_util::localization::translate("user"),
        MessageRole::Assistant => burin_tui_util::localization::translate("assistant"),
        MessageRole::System => burin_tui_util::localization::translate("system"),
    }
}

fn recent_messages_with_role(timeline: &TimelineStore, role: MessageRole) -> Vec<&Message> {
    timeline
        .messages()
        .filter(|message| message.role == role && !message.text.trim().is_empty())
        .collect()
}

fn recent_assistant_messages(timeline: &TimelineStore) -> Vec<&Message> {
    recent_messages_with_role(timeline, MessageRole::Assistant)
}

fn resolve_role_message<'a>(
    timeline: &'a TimelineStore,
    role: MessageRole,
    raw_target: Option<&str>,
) -> Option<&'a Message> {
    let target = normalized_latest_target(raw_target);
    let messages = recent_messages_with_role(timeline, role);
    let Some(target) = target else {
        return messages.into_iter().next_back();
    };
    if let Some(exact) = messages
        .iter()
        .copied()
        .find(|message| message.id == target)
    {
        return Some(exact);
    }
    if let Ok(n) = target.parse::<usize>() {
        if n > 0 {
            let index = messages.len().checked_sub(n)?;
            return messages.get(index).copied();
        }
    }
    None
}

fn normalized_latest_target(raw_target: Option<&str>) -> Option<&str> {
    raw_target
        .map(str::trim)
        .filter(|target| !target.is_empty() && *target != "latest" && *target != "last")
}

fn copy_text_to_clipboard(text: &str) -> Result<usize, String> {
    let body = strip_ansi(text);
    if body.trim().is_empty() {
        return Err(burin_tui_util::localization::translate("Nothing to copy.").to_string());
    }
    write_clipboard_text(&body)?;
    Ok(body.len())
}

pub(super) fn copy_secret_to_clipboard(secret: &str) -> Result<usize, String> {
    if secret.is_empty() {
        return Err(burin_tui_util::localization::translate("Nothing to copy.").to_string());
    }
    write_clipboard_text(secret)?;
    Ok(secret.len())
}

fn copy_file_to_clipboard(path: &Path) -> Result<usize, String> {
    let metadata = std::fs::metadata(path).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not read saved output {}: {error}",
            path.display(),
            error = error
        )
    })?;
    let bytes = usize::try_from(metadata.len()).map_err(|_| {
        burin_tui_util::localized_format!(
            "Saved output {} is too large to copy on this platform.",
            path.display()
        )
    })?;
    if bytes == 0 {
        return Err(burin_tui_util::localized_format!(
            "Saved output {} is empty.",
            path.display()
        ));
    }
    let text = std::fs::read_to_string(path).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not read saved output {} as text: {error}",
            path.display(),
            error = error
        )
    })?;
    write_clipboard_text(&text)?;
    Ok(bytes)
}

fn write_clipboard_text(text: &str) -> Result<(), String> {
    #[cfg(test)]
    {
        if let Ok(path) = std::env::var("BURIN_TEST_CLIPBOARD_OUTPUT") {
            std::fs::write(&path, text).map_err(|error| {
                burin_tui_util::localized_format!(
                    "Failed to write test clipboard output {path}: {error}",
                    error = error,
                    path = path
                )
            })?;
            return Ok(());
        }
    }

    let clipboard = PROCESS_CLIPBOARD.get_or_init(|| Mutex::new(None));
    let mut clipboard = clipboard.lock().map_err(|_| {
        burin_tui_util::localization::translate("Clipboard state is unavailable.").to_string()
    })?;
    if clipboard.is_none() {
        *clipboard = Some(arboard::Clipboard::new().map_err(|error| {
            burin_tui_util::localized_format!(
                "Could not access the system clipboard: {error}",
                error = error
            )
        })?);
    }
    let clipboard = clipboard.as_mut().ok_or_else(|| {
        burin_tui_util::localization::translate("Clipboard state is unavailable.").to_string()
    })?;
    clipboard.set_text(text.to_string()).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not write to the system clipboard: {error}",
            error = error
        )
    })
}

fn open_file_path(path: &Path) -> bool {
    for (command, mut args) in file_open_commands() {
        args.push(path.to_string_lossy().to_string());
        let Ok(status) = Command::new(command)
            .args(args)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
        else {
            continue;
        };
        if status.success() {
            return true;
        }
    }
    false
}

fn file_open_commands() -> Vec<(String, Vec<String>)> {
    if let Ok(raw) = std::env::var("BURIN_TUI_OPEN_COMMAND") {
        if let Some(parts) = shlex::split(&raw) {
            if let Some((command, args)) = parts.split_first() {
                return vec![(command.clone(), args.to_vec())];
            }
        }
    }
    match std::env::consts::OS {
        "macos" => vec![("open".to_string(), vec![])],
        "linux" => vec![("xdg-open".to_string(), vec![])],
        "windows" => vec![(
            "cmd".to_string(),
            vec!["/C".to_string(), "start".to_string(), "".to_string()],
        )],
        _ => vec![],
    }
}

fn resolve_spool_path(project_root: &str, spool_path: &str) -> PathBuf {
    let path = Path::new(spool_path);
    if path.is_absolute() {
        path.to_path_buf()
    } else {
        Path::new(project_root).join(path)
    }
}

fn limit_lines(text: &str, max_lines: usize) -> String {
    let lines = text.lines().collect::<Vec<_>>();
    if lines.len() <= max_lines {
        return text.to_string();
    }
    let hidden = lines.len() - max_lines;
    burin_tui_util::localized_format!(
        "{}\n... additional lines: {hidden} (use /peek full for the full resident diff)",
        lines
            .into_iter()
            .take(max_lines)
            .collect::<Vec<_>>()
            .join("\n"),
        hidden = hidden
    )
}

pub(super) fn resolve_paste_chip<'a>(
    pastes: &'a [PasteChip],
    raw_target: Option<&str>,
) -> Option<&'a PasteChip> {
    if pastes.is_empty() {
        return None;
    }
    let target = normalized_latest_target(raw_target);
    let Some(target) = target else {
        return pastes.last();
    };
    let normalized = target.strip_prefix('#').unwrap_or(target);
    if let Some(exact) = pastes.iter().find(|chip| chip.id == normalized) {
        return Some(exact);
    }
    if let Ok(n) = normalized.parse::<usize>() {
        if n > 0 {
            let index = pastes.len().checked_sub(n)?;
            return pastes.get(index);
        }
    }
    None
}

/// Bounded preview of a large text payload: shared by `/show-paste` and the
/// `!` shell-passthrough transcript note (#2222).
pub(crate) fn paste_preview(text: &str) -> (String, bool) {
    let mut preview = String::new();
    let mut chars = 0usize;
    let mut truncated = false;
    'lines: for (line_index, line) in text.split('\n').enumerate() {
        if line_index >= PASTE_PREVIEW_MAX_LINES {
            truncated = true;
            break;
        }
        if line_index > 0 {
            preview.push('\n');
            chars += 1;
        }
        for ch in line.chars() {
            if chars >= PASTE_PREVIEW_MAX_CHARS {
                truncated = true;
                break 'lines;
            }
            preview.push(ch);
            chars += 1;
        }
    }
    (preview, truncated)
}

pub(super) fn show_paste_notice(chip: &PasteChip) -> String {
    let (preview, truncated) = paste_preview(&chip.full_text);
    let mut notice = burin_tui_util::localized_format!(
        "Composer paste {}: line count {}, size {}.",
        chip.id,
        chip.line_count,
        format_bytes(chip.byte_len as u64)
    );
    if preview.is_empty() {
        notice.push_str(burin_tui_util::localization::translate("\n(empty paste)"));
    } else {
        notice.push('\n');
        notice.push_str(&preview);
    }
    if truncated {
        notice.push_str(burin_tui_util::localization::translate(
            "\n... preview truncated; the full paste remains attached in the composer.",
        ));
    }
    notice
}

/// Spool `chip`'s full text under `.burin/composer-pastes/` and open it in the
/// user's pager/opener (the same `open_file_path` seam `/expand open` uses).
/// This is the `/show-paste` residual completion: the bounded inline preview
/// stays available via `/show-paste preview`, while the default opens the whole
/// payload in `$PAGER`.
pub(super) fn open_paste_in_pager(project_root: &str, chip: &PasteChip) -> Result<String, String> {
    let spool_path = spool_paste_text(project_root, chip).map_err(|error| {
        burin_tui_util::localized_format!(
            "Could not save composer paste {}: {error}",
            chip.id,
            error = error
        )
    })?;
    let path = resolve_spool_path(project_root, &spool_path);
    if open_file_path(&path) {
        Ok(burin_tui_util::localized_format!(
            "opened composer paste {} ({}) in your pager: {spool_path}",
            chip.id,
            format_bytes(chip.byte_len as u64),
            spool_path = spool_path
        ))
    } else {
        Err(burin_tui_util::localized_format!("Saved composer paste {} to {spool_path}, but no opener succeeded (set $BURIN_TUI_OPEN_COMMAND).",
            chip.id, spool_path = spool_path))
    }
}

/// Write `chip.full_text` to a fresh `.burin/composer-pastes/<stem>.txt` and
/// return the project-relative path. Mirrors the tool-result spool layout; kept
/// local to the composer helpers rather than coupling to core preview internals.
fn spool_paste_text(project_root: &str, chip: &PasteChip) -> std::io::Result<String> {
    use std::io::Write;
    let dir =
        burin_tui_util::burin_dir::ensure_project_burin_subdir(project_root, "composer-pastes")?;
    let stem = safe_paste_stem(&chip.id);
    for suffix in 0..1000 {
        let filename = if suffix == 0 {
            format!("{stem}.txt")
        } else {
            format!("{stem}-{suffix}.txt")
        };
        let path = dir.join(&filename);
        let mut file = match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&path)
        {
            Ok(file) => file,
            Err(error) if error.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(error) => return Err(error),
        };
        file.write_all(chip.full_text.as_bytes())?;
        return Ok(format!(".burin/composer-pastes/{filename}"));
    }
    Err(std::io::Error::new(
        std::io::ErrorKind::AlreadyExists,
        "could not choose a unique composer-paste filename",
    ))
}

/// Sanitize a paste id into a filesystem-safe spool stem (`paste-<id>`).
fn safe_paste_stem(id: &str) -> String {
    let stem: String = id
        .chars()
        .map(|c| {
            if c.is_ascii_alphanumeric() || matches!(c, '-' | '_') {
                c
            } else {
                '_'
            }
        })
        .take(80)
        .collect();
    if stem.is_empty() {
        "paste".to_string()
    } else {
        format!("paste-{stem}")
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn chip(id: &str, text: &str) -> PasteChip {
        PasteChip {
            id: id.to_string(),
            full_text: text.to_string(),
            byte_len: text.len(),
            line_count: text.lines().count().max(1),
        }
    }

    #[test]
    fn spool_paste_text_writes_full_payload_under_burin_dir() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_string_lossy().to_string();
        let rel = spool_paste_text(&root, &chip("ab12", "line one\nline two\n")).unwrap();
        assert_eq!(rel, ".burin/composer-pastes/paste-ab12.txt");
        let written = std::fs::read_to_string(dir.path().join(&rel)).unwrap();
        assert_eq!(written, "line one\nline two\n");
    }

    #[test]
    fn spool_paste_text_does_not_clobber_existing_spool() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_string_lossy().to_string();
        let first = spool_paste_text(&root, &chip("dup", "a")).unwrap();
        let second = spool_paste_text(&root, &chip("dup", "b")).unwrap();
        assert_eq!(first, ".burin/composer-pastes/paste-dup.txt");
        assert_eq!(second, ".burin/composer-pastes/paste-dup-1.txt");
    }

    #[test]
    fn safe_paste_stem_sanitizes_and_prefixes() {
        assert_eq!(safe_paste_stem("ab-12_x"), "paste-ab-12_x");
        assert_eq!(safe_paste_stem("a/b c"), "paste-a_b_c");
        assert_eq!(safe_paste_stem(""), "paste");
    }

    #[test]
    fn spool_diff_text_writes_full_diff_under_burin_dir() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_string_lossy().to_string();
        let rel = spool_diff_text(&root, "edit-1", "@@ -1 +1 @@\n-a\n+b\n").unwrap();
        assert_eq!(rel, ".burin/tool-diffs/diff-edit-1.diff");
        let written = std::fs::read_to_string(dir.path().join(&rel)).unwrap();
        assert_eq!(written, "@@ -1 +1 @@\n-a\n+b\n");
    }

    #[test]
    fn spool_diff_text_does_not_clobber_existing_spool() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().to_string_lossy().to_string();
        let first = spool_diff_text(&root, "dup", "a").unwrap();
        let second = spool_diff_text(&root, "dup", "b").unwrap();
        assert_eq!(first, ".burin/tool-diffs/diff-dup.diff");
        assert_eq!(second, ".burin/tool-diffs/diff-dup-1.diff");
    }

    #[test]
    fn safe_diff_stem_sanitizes_and_prefixes() {
        assert_eq!(safe_diff_stem("ab-12_x"), "diff-ab-12_x");
        assert_eq!(safe_diff_stem("a/b c"), "diff-a_b_c");
        assert_eq!(safe_diff_stem(""), "diff");
    }

    #[test]
    fn extract_code_blocks_drops_fences_and_language_tags() {
        let text =
            "Here you go:\n```rust\nfn main() {}\n```\nand a shell block:\n```sh\nls -a\n```\n";
        let blocks = extract_code_blocks(text);
        assert_eq!(
            blocks,
            vec!["fn main() {}".to_string(), "ls -a".to_string()]
        );
    }

    #[test]
    fn extract_code_blocks_supports_tilde_fences_and_unterminated_trailing() {
        let tilde = "~~~\nplain\n~~~";
        assert_eq!(extract_code_blocks(tilde), vec!["plain".to_string()]);
        // A backtick run inside a tilde fence is body, not a close.
        let nested = "~~~\n```\ninner\n```\n~~~";
        assert_eq!(
            extract_code_blocks(nested),
            vec!["```\ninner\n```".to_string()]
        );
        // Unterminated trailing fence is still captured.
        let truncated = "```\nstill code";
        assert_eq!(
            extract_code_blocks(truncated),
            vec!["still code".to_string()]
        );
    }

    #[test]
    fn extract_code_blocks_returns_empty_without_fences() {
        assert!(extract_code_blocks("just prose, no code").is_empty());
    }

    #[test]
    fn parse_block_selector_accepts_hash_and_bare_positive_ints_only() {
        assert_eq!(parse_block_selector("#2"), Some(2));
        assert_eq!(parse_block_selector(" 3 "), Some(3));
        assert_eq!(parse_block_selector("0"), None);
        assert_eq!(parse_block_selector("x"), None);
        assert_eq!(parse_block_selector("#"), None);
    }
}
