//! The one owner of what a transcript row *is*.
//!
//! Two renderers draw the same timeline: the 2D panel layout and the linear,
//! screen-reader-first stream. Both used to carry their own idea of when
//! adjacent rows fold together, which meant the accessible surface could
//! silently disagree with the visible one about how many tool calls happened.
//!
//! This module is the single answer. It is a pure function from timeline items
//! plus a [`TranscriptDensity`] to a list of blocks. No styling, no ratatui, no
//! I/O. A renderer decides how a block *looks*; it no longer decides what a
//! block *is*.

use crate::density::TranscriptDensity;
use crate::notice_class::{classify, NoticeClass};
use crate::timeline::{Notice, PurposeLabel, TimelineItem, TimelineKind};
use crate::transcript_density_generated::{
    EXPLORATION_TOOL_NAMES, EXPLORATION_TOOL_SEGMENTS, ROUTINE_TOOL_NAMES,
};
use crate::{Message, ToolCallEntry, ToolStatus};

/// Tools whose consecutive rows collapse into one exploration line
/// (burin#5349). Mirrors the Harn `side_effect_level: "read_only"` product
/// surface the TUI commonly shows while the agent is looking around — not
/// every read-only annotation, only the ones that clutter a transcript when
/// emitted per call.
///
/// This is a classification of the model, not of its presentation, which is
/// why it lives beside the projection rather than in a renderer. The tables come
/// from `spec/transcript-density.json` so the IDE folds the same tools.
/// Calls whose job is to watch a command started earlier (`wait_command`,
/// `poll_command`, `read_command_output`, `kill_command`) rather than to do
/// work of their own. While one is in flight the activity row already says
/// what is being waited for, so it has no row of its own.
pub fn observes_a_command(name: &str) -> bool {
    matches!(
        name,
        "wait_command" | "poll_command" | "read_command_output" | "kill_command"
    )
}

pub fn is_exploration_tool(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    EXPLORATION_TOOL_NAMES.contains(&lower.as_str())
        || lower
            .split(|c: char| !c.is_ascii_alphanumeric())
            .any(|segment| EXPLORATION_TOOL_SEGMENTS.contains(&segment))
}

/// Routine work (a command, a state check, a plan) that folds into the same
/// activity row as exploration at standard density. Exact names only, from
/// `spec/transcript-density.json`, so the IDE folds the same calls.
pub fn is_routine_tool(name: &str) -> bool {
    ROUTINE_TOOL_NAMES.contains(&name.to_ascii_lowercase().as_str())
}

/// What makes two adjacent tool calls the same group.
///
/// [`Self::Solitary`] carries the row's own identity, so two solitary rows are
/// never equal and the grouping loop needs no special case for a row that
/// cannot be grouped.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ToolGroupKey<'a> {
    /// One canonical tool name. `Read ×7`.
    Name(&'a str),
    /// The activity family: exploration plus routine work, which folds
    /// across differing names into a single row.
    Exploration,
    /// This row stands alone and never joins a neighbour.
    Solitary(u64),
}

/// One renderable unit of transcript.
#[derive(Clone, Debug)]
pub enum TranscriptBlock<'a> {
    /// A user, assistant, or system message.
    Message(&'a Message),
    /// A Harn-published heading over the tool calls that follow it.
    PurposeLabel(&'a PurposeLabel),
    /// A single notice that earned its own row.
    Notice(&'a Notice),
    /// Two or more consecutive same-code notices, summarised by count.
    NoticeGroup {
        /// The shared diagnostic code.
        code: &'a str,
        /// How many rows were folded. Always at least two.
        count: usize,
    },
    /// A tool call rendered on its own.
    ToolCall(&'a ToolCallEntry),
    /// Two or more consecutive tool calls sharing a group key.
    ToolGroup {
        /// Why these rows belong together.
        key: ToolGroupKey<'a>,
        /// The folded calls, in timeline order. Always at least two.
        entries: Vec<&'a ToolCallEntry>,
    },
}

/// True when a tool call must render its expanded block: the reader pinned the
/// row (`/expand`, `/peek`) or the density asks for every detail. Everything
/// else is one line, whatever the result size; a diff or a spooled result is
/// summarised on that line and waits for the reader to open it.
pub fn tool_needs_detail(entry: &ToolCallEntry, density: TranscriptDensity) -> bool {
    entry.expanded || entry.peeked || density.forces_tool_detail()
}

/// True when a tool call may join a group at `density`.
///
/// A pinned row stays addressable for `/expand` and `/peek`. A failed,
/// parse-aborted, or stopped row keeps its own row so a failure or an
/// uncertain outcome is never summed away into a count. A cache-evicted row keeps its own row so the eviction notice is not
/// folded out of sight.
pub fn tool_groupable(entry: &ToolCallEntry, density: TranscriptDensity) -> bool {
    if entry.output_preview_evicted || entry.detail_preview_evicted {
        return false;
    }
    if matches!(
        entry.status,
        ToolStatus::Error | ToolStatus::ParseAborted | ToolStatus::Interrupted
    ) {
        return false;
    }
    !tool_needs_detail(entry, density)
}

/// The group key for one tool call. Density enters the grouping rule here and
/// nowhere else.
pub fn tool_group_key(entry: &ToolCallEntry, density: TranscriptDensity) -> ToolGroupKey<'_> {
    if !tool_groupable(entry, density) {
        return ToolGroupKey::Solitary(entry.row_key);
    }
    match density {
        // Every call is worth its own row when the reader is auditing. In
        // practice `forces_tool_detail` has already made this unreachable; the
        // arm is written out so the intent survives a change to that rule.
        TranscriptDensity::Full => ToolGroupKey::Solitary(entry.row_key),
        // Group by what the tool *is*, so a burst of edits reads `Edit ×3`
        // rather than three rows.
        TranscriptDensity::Minimal => ToolGroupKey::Name(entry.name.as_str()),
        // The shipped rule: exploration folds across differing names, real work
        // keeps its own row.
        TranscriptDensity::Standard => {
            if is_exploration_tool(&entry.name) || is_routine_tool(&entry.name) {
                ToolGroupKey::Exploration
            } else {
                ToolGroupKey::Solitary(entry.row_key)
            }
        }
    }
}

/// True when a notice may join a same-code group. An actionable notice never
/// folds: a count is not a substitute for the thing the reader has to do.
fn notice_groupable(notice: &Notice) -> Option<&str> {
    (classify(notice) != NoticeClass::Actionable)
        .then_some(notice.code.as_deref())
        .flatten()
}

/// Project timeline items into renderable blocks at `density`.
///
/// Grouping runs over what survives the density filter, so a hidden notice in
/// the middle of a run of tool calls does not break the run. A row the reader
/// cannot see must not change how the rows they *can* see are arranged.
pub fn project<'a>(
    items: impl IntoIterator<Item = &'a TimelineItem>,
    density: TranscriptDensity,
) -> Vec<TranscriptBlock<'a>> {
    let visible: Vec<&TimelineItem> = items
        .into_iter()
        .filter(|item| match &item.kind {
            TimelineKind::Notice(notice) => classify(notice).is_visible_at(density),
            // Recorded model guidance is not a primary transcript row.
            TimelineKind::Advisory(_) => false,
            // One waiting state: the activity row names the wait, so the
            // in-flight watcher does not also get a row.
            TimelineKind::ToolCall(entry) => {
                !(observes_a_command(&entry.name)
                    && matches!(entry.status, ToolStatus::Pending | ToolStatus::Running))
            }
            _ => true,
        })
        .collect();

    let mut blocks: Vec<TranscriptBlock<'a>> = Vec::new();
    let mut index = 0usize;
    while index < visible.len() {
        match &visible[index].kind {
            TimelineKind::Message(message) => {
                blocks.push(TranscriptBlock::Message(message));
                index += 1;
            }
            TimelineKind::PurposeLabel(label) => {
                blocks.push(TranscriptBlock::PurposeLabel(label));
                index += 1;
            }
            TimelineKind::Advisory(_) => unreachable!("advisories are filtered before grouping"),
            TimelineKind::ToolCall(entry) => {
                let key = tool_group_key(entry, density);
                let mut entries = vec![entry.as_ref()];
                let mut look_ahead = index + 1;
                while look_ahead < visible.len() {
                    // Any other kind of item ends the run. This is the rule the
                    // brief asks for: a group is broken by interleaved prose or
                    // by any other kind of transcript event.
                    let TimelineKind::ToolCall(next) = &visible[look_ahead].kind else {
                        break;
                    };
                    if tool_group_key(next, density) != key {
                        break;
                    }
                    entries.push(next.as_ref());
                    look_ahead += 1;
                }
                if entries.len() == 1 {
                    blocks.push(TranscriptBlock::ToolCall(entries[0]));
                } else {
                    blocks.push(TranscriptBlock::ToolGroup { key, entries });
                }
                index = look_ahead;
            }
            TimelineKind::Notice(notice) => {
                let Some(code) = notice_groupable(notice) else {
                    blocks.push(TranscriptBlock::Notice(notice));
                    index += 1;
                    continue;
                };
                let mut look_ahead = index + 1;
                while look_ahead < visible.len() {
                    let TimelineKind::Notice(next) = &visible[look_ahead].kind else {
                        break;
                    };
                    if notice_groupable(next) != Some(code) {
                        break;
                    }
                    look_ahead += 1;
                }
                let count = look_ahead - index;
                if count > 1 {
                    blocks.push(TranscriptBlock::NoticeGroup { code, count });
                    index = look_ahead;
                } else {
                    blocks.push(TranscriptBlock::Notice(notice));
                    index += 1;
                }
            }
        }
    }
    blocks
}

#[cfg(test)]
#[path = "transcript_projection/tests.rs"]
mod tests;
